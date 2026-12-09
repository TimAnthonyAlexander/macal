import EventKit
import Foundation
import MacalKit

/// EventKit cannot answer invitations (`EKEvent.attendees` is read-only), so Macal answers by
/// mail and keeps the calendar in step itself: it creates or updates the event in the chosen
/// calendar, but only when the server has not added the invitation already (Google and
/// Exchange often do). Events are matched by `calendarItemExternalIdentifier == UID` before
/// anything is inserted. Only copies Macal created are ever removed on Decline.
extension CalendarStore {
    enum InvitationCalendarError: LocalizedError {
        case readOnlyCalendar

        var errorDescription: String? { "The selected calendar is read-only." }
    }

    /// The invitation's day in visible calendars, without the invitation's own events, for the
    /// card's time strip. Nil without full calendar access.
    func invitationDayEvents(in window: DateInterval, invitation: Invitation, copies: [InvitationCalendarCopy]) -> [CalendarEvent]? {
        guard access == .granted else { return nil }
        let own = Set((serverEvents(uid: invitation.event.uid) + copies.compactMap(event(for:))).compactMap(\.eventIdentifier))
        return events(in: window).filter { event in
            !event.belongsInAllDayRow && !(event.eventIdentifier.map(own.contains) ?? false)
        }
    }

    /// Applies an answer to the calendar. `copy` is the event Macal created for this invitation
    /// before; `seriesCopy` the one it created for the whole series when `invitation` is one
    /// occurrence. Returns the copy Macal keeps afterwards. Does nothing without full access.
    func applyInvitationAnswer(
        _ answer: InvitationReply.Answer, invitation: Invitation, calendarID: String?,
        copy: InvitationCalendarCopy?, seriesCopy: InvitationCalendarCopy?
    ) throws -> InvitationCalendarCopy? {
        guard access == .granted, let eventStore else { return copy }
        let mine = copy.flatMap(event(for:))
        let server = serverEvents(uid: invitation.event.uid).filter { $0.calendarItemIdentifier != mine?.calendarItemIdentifier }

        // One occurrence of a series that is already in a calendar: change that occurrence.
        if invitation.event.recurrenceID != nil, mine == nil {
            if !server.isEmpty { return nil }
            if let series = seriesCopy.flatMap(event(for:)), let occurrence = occurrence(of: series, invitation: invitation) {
                if answer == .decline {
                    try eventStore.remove(occurrence, span: .thisEvent, commit: true)
                } else {
                    fill(occurrence, from: invitation, answer: answer, isOccurrence: true)
                    try eventStore.save(occurrence, span: .thisEvent, commit: true)
                }
                return nil
            }
        }

        if answer == .decline || !server.isEmpty {
            // Declined, or the server keeps the event itself: Macal's own copy goes, nothing else.
            if let mine { try eventStore.remove(mine, span: .futureEvents, commit: true) }
            return nil
        }
        guard let calendarID, let calendar = eventStore.calendar(withIdentifier: calendarID) else { return copy }
        guard calendar.allowsContentModifications else { throw InvitationCalendarError.readOnlyCalendar }
        let event = mine ?? EKEvent(eventStore: eventStore)
        event.calendar = calendar
        fill(event, from: invitation, answer: answer, isOccurrence: false)
        try eventStore.save(event, span: .futureEvents, commit: true)
        return InvitationCalendarCopy(calendarItemIdentifier: event.calendarItemIdentifier, calendarID: calendarID)
    }

    /// Whether "Remove from Calendar" has something to remove for a canceled invitation.
    func hasCanceledInvitationEvent(_ invitation: Invitation, copy: InvitationCalendarCopy?, seriesCopy: InvitationCalendarCopy?) -> Bool {
        !canceledEvents(invitation, copy: copy, seriesCopy: seriesCopy).isEmpty
    }

    /// Removes a canceled event the user asked to remove: Macal's copy and the server's
    /// (only the canceled occurrence when the cancellation names one).
    func removeCanceledInvitation(_ invitation: Invitation, copy: InvitationCalendarCopy?, seriesCopy: InvitationCalendarCopy?) throws {
        guard let eventStore else { return }
        let span: EKSpan = invitation.event.recurrenceID == nil ? .futureEvents : .thisEvent
        for event in canceledEvents(invitation, copy: copy, seriesCopy: seriesCopy) {
            try eventStore.remove(event, span: span, commit: false)
        }
        try eventStore.commit()
    }

    // MARK: Matching

    private func canceledEvents(_ invitation: Invitation, copy: InvitationCalendarCopy?, seriesCopy: InvitationCalendarCopy?) -> [EKEvent] {
        guard access == .granted else { return [] }
        var candidates = serverEvents(uid: invitation.event.uid)
        if let mine = copy.flatMap(event(for:)) { candidates.append(mine) }
        if invitation.event.recurrenceID != nil, let series = seriesCopy.flatMap(event(for:)) { candidates.append(series) }
        var seen = Set<String>()
        return candidates
            .filter { seen.insert($0.calendarItemIdentifier).inserted && $0.calendar?.allowsContentModifications == true }
            .compactMap { event in
                guard invitation.event.recurrenceID != nil, event.hasRecurrenceRules else { return event }
                return occurrence(of: event, invitation: invitation)
            }
    }

    /// Events the server added for this UID (Google, Exchange, iCloud put invitations into the
    /// calendar themselves).
    private func serverEvents(uid: String) -> [EKEvent] {
        guard let eventStore, !uid.isEmpty else { return [] }
        return eventStore.calendarItems(withExternalIdentifier: uid).compactMap { $0 as? EKEvent }
    }

    private func event(for copy: InvitationCalendarCopy) -> EKEvent? {
        eventStore?.calendarItem(withIdentifier: copy.calendarItemIdentifier) as? EKEvent
    }

    /// The occurrence of `series` that the invitation's RECURRENCE-ID names.
    private func occurrence(of series: EKEvent, invitation: Invitation) -> EKEvent? {
        guard let eventStore, let recurrence = invitation.event.recurrenceID,
              let original = invitation.calendar.date(of: recurrence.value, localZone: .autoupdatingCurrent)
        else { return nil }
        let predicate = eventStore.predicateForEvents(
            withStart: original.addingTimeInterval(-60), end: original.addingTimeInterval(60),
            calendars: series.calendar.map { [$0] })
        return eventStore.events(matching: predicate).first {
            $0.calendarItemIdentifier == series.calendarItemIdentifier
                && ($0.occurrenceDate == original || $0.startDate == original)
        }
    }

    // MARK: Writing

    private func fill(_ event: EKEvent, from invitation: Invitation, answer: InvitationReply.Answer, isOccurrence: Bool) {
        let zone = TimeZone.autoupdatingCurrent
        let source = invitation.event
        event.title = invitation.title.isEmpty ? "Invitation" : invitation.title
        event.isAllDay = invitation.isAllDay
        if let start = invitation.start(localZone: zone) {
            let end = invitation.end(localZone: zone) ?? start
            event.startDate = start
            if invitation.isAllDay {
                // EventKit's all-day end is the last day covered; iCalendar's is the day after.
                let calendar = Calendar.autoupdatingCurrent
                event.endDate = max(start, calendar.date(byAdding: .day, value: -1, to: end) ?? start)
            } else {
                event.endDate = end
            }
        }
        if !invitation.isAllDay, let value = source.start?.value, let start = invitation.start(localZone: zone),
           let organizerZone = invitation.calendar.timeZone(of: value, at: start) {
            // Repeats follow the organizer's daylight-saving changes.
            event.timeZone = organizerZone
        }
        event.location = source.location
        event.notes = source.description
        event.url = source.url
        event.availability = answer == .maybe ? .tentative : .busy
        if !isOccurrence, source.recurrenceID == nil {
            event.recurrenceRules = source.rrule
                .flatMap { RecurrenceRule.Pattern($0, timeZone: event.timeZone ?? zone) }
                .map { [EKRecurrenceRule(pattern: $0)] }
        }
    }
}

extension AppModel {
    /// Puts an answer into the calendar (see `CalendarStore.applyInvitationAnswer`) and
    /// remembers the copy. Returns a sentence for the user on failure. Sending the answer is
    /// `InvitationService.answer`. Used by the invitation card and the event view.
    func applyInvitationAnswerToCalendar(_ answer: InvitationReply.Answer, invitation: Invitation, calendarID: String?) -> String? {
        guard let service = invitations, calendarStore.access == .granted else { return nil }
        let record = service.records.record(for: invitation.key)
        let series = service.records.record(for: InvitationKey(uid: invitation.event.uid, recurrenceID: nil, sequence: 0))
        do {
            let copy = try calendarStore.applyInvitationAnswer(
                answer, invitation: invitation, calendarID: calendarID,
                copy: record?.calendarCopy, seriesCopy: series?.calendarCopy)
            service.records.setCalendar(calendarID, copy: copy, for: invitation.key)
            return nil
        } catch {
            return "Couldn’t update the calendar. \(error.localizedDescription)"
        }
    }

    /// The unanswered invitation in mail for the calendar event with iCalendar UID `uid`, with
    /// the message it came in. Nil when the message isn't among the cached Inbox messages.
    func unansweredInvitation(uid: String) async -> (message: MessageSummary, invitation: Invitation)? {
        guard let service = invitations, !uid.isEmpty else { return nil }
        for await messages in service.unansweredInvitations() {
            var match: (MessageSummary, Invitation)?
            for message in messages {
                guard let invitation = await service.invitation(in: message), invitation.event.uid == uid else { continue }
                // Prefer the invitation to the whole event over one for a single occurrence.
                if match == nil || invitation.event.recurrenceID == nil { match = (message, invitation) }
            }
            return match
        }
        return nil
    }
}

private extension EKRecurrenceRule {
    convenience init(pattern: RecurrenceRule.Pattern) {
        let frequency: EKRecurrenceFrequency = switch pattern.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        }
        let days = pattern.days.compactMap { day -> EKRecurrenceDayOfWeek? in
            guard let weekday = EKWeekday(rawValue: day.weekday) else { return nil }
            return EKRecurrenceDayOfWeek(weekday, weekNumber: day.ordinal)
        }
        let end: EKRecurrenceEnd? = if let count = pattern.count {
            EKRecurrenceEnd(occurrenceCount: count)
        } else if let until = pattern.until {
            EKRecurrenceEnd(end: until)
        } else {
            nil
        }
        self.init(
            recurrenceWith: frequency, interval: pattern.interval,
            daysOfTheWeek: days.isEmpty ? nil : days,
            daysOfTheMonth: pattern.monthDays.isEmpty ? nil : pattern.monthDays.map { NSNumber(value: $0) },
            monthsOfTheYear: pattern.months.isEmpty ? nil : pattern.months.map { NSNumber(value: $0) },
            weeksOfTheYear: nil, daysOfTheYear: nil,
            setPositions: pattern.setPositions.isEmpty ? nil : pattern.setPositions.map { NSNumber(value: $0) },
            end: end)
    }
}
