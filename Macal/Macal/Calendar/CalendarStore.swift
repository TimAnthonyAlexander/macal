import AppKit
import EventKit
import Foundation
import MacalKit
import Observation
import SwiftUI

/// Wraps EKEventStore for the calendar UI: authorization, calendars grouped by account,
/// per-calendar visibility, range queries and event writes.
@MainActor
@Observable
final class CalendarStore {
    enum Access {
        case notDetermined, denied, writeOnly, granted
    }

    struct StoreError: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private(set) var access: Access
    private(set) var sourceGroups: [CalendarSourceGroup] = []
    /// Increments whenever the underlying data changes; views reload their range on change.
    private(set) var revision = 0
    var error: StoreError?

    private(set) var hiddenCalendarIDs: Set<String>

    /// The last copied or cut event. Kept here so it outlives the calendar view.
    @ObservationIgnored var clipboard = EventClipboard<CalendarEvent>()

    /// Internal for the invitation extension (`CalendarStore+Invitations.swift`).
    @ObservationIgnored let eventStore: EKEventStore?
    @ObservationIgnored private var changeObserver: NSObjectProtocol?
    @ObservationIgnored private var inMemoryEvents: [CalendarEvent] = []

    private static let hiddenKey = "calendar.hiddenCalendarIDs"

    init() {
        let store = EKEventStore()
        eventStore = store
        access = Self.mapAccess(EKEventStore.authorizationStatus(for: .event))
        hiddenCalendarIDs = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadSources()
                self?.revision += 1
            }
        }
        if access == .granted { reloadSources() }
    }

    /// In-memory store with no EventKit backing. Used by SwiftUI previews only.
    init(inMemoryGroups: [CalendarSourceGroup], events: [CalendarEvent]) {
        eventStore = nil
        access = .granted
        hiddenCalendarIDs = []
        sourceGroups = inMemoryGroups
        inMemoryEvents = events
    }

    // MARK: Authorization

    func requestAccess() async {
        guard let eventStore else { return }
        do {
            _ = try await eventStore.requestFullAccessToEvents()
        } catch {
            self.error = StoreError(title: "Calendar Access Failed", message: error.localizedDescription)
        }
        access = Self.mapAccess(EKEventStore.authorizationStatus(for: .event))
        if access == .granted {
            eventStore.reset()
            reloadSources()
            revision += 1
        }
    }

    func openPrivacySettings() {
        let link = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars"
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    private static func mapAccess(_ status: EKAuthorizationStatus) -> Access {
        switch status {
        case .fullAccess: .granted
        case .writeOnly: .writeOnly
        case .notDetermined: .notDetermined
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }

    // MARK: Calendars

    var allCalendars: [CalendarInfo] { sourceGroups.flatMap(\.calendars) }

    var writableCalendars: [CalendarInfo] { allCalendars.filter(\.allowsModifications) }

    func calendar(withID id: String) -> CalendarInfo? {
        allCalendars.first { $0.id == id }
    }

    /// The calendar new events go to: the system default when writable, else the first writable one.
    var defaultCalendarID: String? {
        if let id = eventStore?.defaultCalendarForNewEvents?.calendarIdentifier,
           writableCalendars.contains(where: { $0.id == id }) {
            return id
        }
        return writableCalendars.first(where: { isVisible($0.id) })?.id ?? writableCalendars.first?.id
    }

    func isVisible(_ calendarID: String) -> Bool {
        !hiddenCalendarIDs.contains(calendarID)
    }

    func setVisible(_ visible: Bool, calendarID: String) {
        if visible {
            hiddenCalendarIDs.remove(calendarID)
        } else {
            hiddenCalendarIDs.insert(calendarID)
        }
        UserDefaults.standard.set(Array(hiddenCalendarIDs).sorted(), forKey: Self.hiddenKey)
        revision += 1
    }

    private func reloadSources() {
        guard let eventStore else { return }
        sourceGroups = eventStore.sources
            .compactMap { source -> CalendarSourceGroup? in
                let calendars = source.calendars(for: .event)
                    .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    .map { calendar in
                        CalendarInfo(
                            id: calendar.calendarIdentifier,
                            title: calendar.title,
                            color: Color(cgColor: calendar.cgColor),
                            allowsModifications: calendar.allowsContentModifications
                        )
                    }
                guard !calendars.isEmpty else { return nil }
                return CalendarSourceGroup(
                    id: source.sourceIdentifier,
                    title: source.title,
                    typeName: Self.typeName(of: source),
                    calendars: calendars
                )
            }
            .sorted { lhs, rhs in
                let lhsRank = Self.sortRank(lhs.typeName), rhsRank = Self.sortRank(rhs.typeName)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
    }

    private static func typeName(of source: EKSource) -> String {
        switch source.sourceType {
        case .local: "On My Mac"
        case .exchange: "Exchange"
        case .calDAV: "CalDAV"
        case .mobileMe: "iCloud"
        case .subscribed: "Subscribed"
        case .birthdays: "Other"
        @unknown default: "Other"
        }
    }

    /// Accounts first, subscriptions and generated calendars last.
    private static func sortRank(_ typeName: String) -> Int {
        switch typeName {
        case "Subscribed": 1
        case "Other": 2
        default: 0
        }
    }

    // MARK: Queries

    /// Event occurrences overlapping `interval` in visible calendars, sorted by start.
    func events(in interval: DateInterval) -> [CalendarEvent] {
        guard access == .granted else { return [] }
        guard let eventStore else {
            return inMemoryEvents
                .filter { isVisible($0.calendarID) && $0.start < interval.end && $0.end > interval.start }
                .sorted { $0.start < $1.start }
        }
        let calendars = eventStore.calendars(for: .event).filter { isVisible($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = eventStore.predicateForEvents(
            withStart: interval.start, end: interval.end, calendars: calendars
        )
        return eventStore.events(matching: predicate)
            .map(Self.snapshot)
            .sorted { $0.start < $1.start }
    }

    private static func snapshot(_ event: EKEvent) -> CalendarEvent {
        let calendar = event.calendar
        let identifier = event.eventIdentifier ?? event.calendarItemIdentifier
        return CalendarEvent(
            id: "\(identifier)|\(event.startDate.timeIntervalSinceReferenceDate)",
            eventIdentifier: event.eventIdentifier,
            title: event.title ?? "",
            start: event.startDate,
            end: event.endDate,
            isAllDay: event.isAllDay,
            calendarID: calendar?.calendarIdentifier ?? "",
            calendarTitle: calendar?.title ?? "",
            color: calendar.map { Color(cgColor: $0.cgColor) } ?? .gray,
            location: event.location?.nilIfBlank,
            notes: event.notes?.nilIfBlank,
            url: event.url,
            isRecurring: event.hasRecurrenceRules || event.isDetached,
            isEditable: calendar?.allowsContentModifications ?? false,
            isFree: event.availability == .free,
            isDeclined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false,
            isInvitation: event.hasAttendees && event.organizer.map { !$0.isCurrentUser } ?? false
        )
    }

    // MARK: Writes

    /// Creates or updates the event described by `draft`. Returns false and sets `error` on failure.
    @discardableResult
    func save(_ draft: EventDraft, span: RecurrenceSpan = .thisEvent) -> Bool {
        write(draft, span: span) != nil
    }

    /// Creates "New Event" (or `title`) at `timing` in the default calendar, right away, for the
    /// event view to open. Returns nil and sets `error` on failure.
    func createEvent(at timing: EventTiming, title: String = "New Event", notes: String = "") -> CalendarEvent? {
        var draft = EventDraft(start: timing.start, end: timing.end, isAllDay: timing.isAllDay, calendarID: defaultCalendarID)
        draft.title = title
        draft.notes = notes
        return write(draft, span: .thisEvent)
    }

    /// Writes `draft` and returns the saved event, or nil after setting `error`.
    private func write(_ draft: EventDraft, span: RecurrenceSpan) -> CalendarEvent? {
        let failureTitle = draft.isNew ? "Couldn't Create Event" : "Couldn't Save Event"
        guard let calendarID = draft.calendarID else {
            error = StoreError(title: failureTitle, message: "There is no calendar you can add events to.")
            return nil
        }
        let (start, end) = Self.normalizedDates(isAllDay: draft.isAllDay, start: draft.start, end: draft.end)

        guard let eventStore else {
            return saveInMemory(draft, calendarID: calendarID, start: start, end: end)
        }

        let event: EKEvent
        if let original = draft.original {
            guard let existing = ekEvent(for: original) else {
                error = StoreError(title: failureTitle, message: "The event no longer exists.")
                return nil
            }
            event = existing
        } else {
            event = EKEvent(eventStore: eventStore)
        }

        guard let calendar = eventStore.calendar(withIdentifier: calendarID),
              calendar.allowsContentModifications else {
            error = StoreError(title: failureTitle, message: "The selected calendar is read-only.")
            return nil
        }

        event.calendar = calendar
        event.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "New Event"
        event.isAllDay = draft.isAllDay
        event.startDate = start
        event.endDate = end
        event.location = draft.location.nilIfBlank
        event.notes = draft.notes.nilIfBlank

        do {
            try eventStore.save(event, span: span.ekSpan, commit: true)
            revision += 1
            return Self.snapshot(event)
        } catch {
            eventStore.reset()
            self.error = StoreError(title: failureTitle, message: error.localizedDescription)
            revision += 1
            return nil
        }
    }

    // MARK: Event view

    /// A failed write from the event view, as one sentence shown in place.
    struct WriteError: Error {
        let message: String
    }

    /// Everything the event view shows for `event`, or nil when it no longer exists.
    func details(for event: CalendarEvent) -> EventDetails? {
        guard eventStore != nil else { return inMemoryDetails(for: event) }
        guard let ekEvent = ekEvent(for: event) else { return nil }
        let calendarWritable = ekEvent.calendar?.allowsContentModifications ?? false
        let organizerIsMe = ekEvent.organizer?.isCurrentUser ?? false
        let isInvitation = ekEvent.hasAttendees && ekEvent.organizer != nil && !organizerIsMe

        var zone: TimeZone?
        if !ekEvent.isAllDay, let eventZone = ekEvent.timeZone,
           eventZone.secondsFromGMT(for: ekEvent.startDate) != TimeZone.autoupdatingCurrent.secondsFromGMT(for: ekEvent.startDate) {
            zone = eventZone
        }

        return EventDetails(
            fields: Self.fields(of: ekEvent),
            otherTimeZone: zone,
            attendees: Self.attendees(of: ekEvent),
            isReadOnly: !calendarWritable || isInvitation,
            canDelete: calendarWritable,
            needsAnswer: isInvitation && (ekEvent.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .pending },
            externalID: ekEvent.calendarItemExternalIdentifier,
            isRecurring: ekEvent.hasRecurrenceRules || ekEvent.isDetached
        )
    }

    /// Writes the parts of `new` that differ from `old` to `event` and returns the saved
    /// occurrence (its identifier and start can change), or a one-sentence error.
    func update(
        _ event: CalendarEvent, from old: EventFields, to new: EventFields, span: RecurrenceSpan
    ) -> Result<CalendarEvent, WriteError> {
        let changes = new.changes(from: old)
        guard let eventStore else { return updateInMemory(event, to: new) }
        guard let ekEvent = ekEvent(for: event) else {
            return .failure(WriteError(message: "The event no longer exists."))
        }
        if changes.contains(.calendar) {
            guard let calendar = eventStore.calendar(withIdentifier: new.calendarID), calendar.allowsContentModifications else {
                return .failure(WriteError(message: "That calendar is read-only."))
            }
            ekEvent.calendar = calendar
        }
        if changes.contains(.title) {
            ekEvent.title = new.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "New Event"
        }
        if changes.contains(.timing) {
            let (start, end) = Self.normalizedDates(isAllDay: new.isAllDay, start: new.start, end: new.end)
            ekEvent.isAllDay = new.isAllDay
            ekEvent.startDate = start
            ekEvent.endDate = end
        }
        if changes.contains(.repeatRule) {
            ekEvent.recurrenceRules = new.repeatRule.map { [EKRecurrenceRule(rule: $0)] }
        }
        if changes.contains(.alerts) {
            ekEvent.alarms = new.alerts.map(EKAlarm.init(alert:))
        }
        if changes.contains(.location) { ekEvent.location = new.location.nilIfBlank }
        if changes.contains(.url) {
            switch EventURL(parsing: new.url) {
            case .none: ekEvent.url = nil
            case .url(let url): ekEvent.url = url
            case .invalid: return .failure(WriteError(message: "That isn’t a web address."))
            }
        }
        if changes.contains(.notes) { ekEvent.notes = new.notes.nilIfBlank }

        do {
            try eventStore.save(ekEvent, span: span.ekSpan, commit: true)
            revision += 1
            return .success(Self.snapshot(ekEvent))
        } catch {
            eventStore.reset()
            revision += 1
            return .failure(WriteError(message: "Couldn’t save the change: \(error.localizedDescription)"))
        }
    }

    /// Deletes from the event view; a one-sentence error on failure.
    func deleteFromEventView(_ event: CalendarEvent, span: RecurrenceSpan) -> WriteError? {
        if delete(event, span: span) { return nil }
        let message = error?.message ?? "The event couldn’t be deleted."
        error = nil
        return WriteError(message: "Couldn’t delete the event: \(message)")
    }

    private static func fields(of event: EKEvent) -> EventFields {
        EventFields(
            title: event.title ?? "",
            isAllDay: event.isAllDay,
            start: event.startDate,
            end: event.endDate,
            repeatRule: event.recurrenceRules?.first.map(EventRepeat.init(rule:)),
            alerts: EventAlerts.sorted((event.alarms ?? []).map(EventAlert.init(alarm:))),
            calendarID: event.calendar?.calendarIdentifier ?? "",
            location: event.location ?? "",
            url: event.url?.absoluteString ?? "",
            notes: event.notes ?? ""
        )
    }

    private static func attendees(of event: EKEvent) -> [EventAttendee] {
        guard event.hasAttendees else { return [] }
        var result: [EventAttendee] = []
        var seen = Set<String>()
        func add(_ participant: EKParticipant, isOrganizer: Bool) {
            let address = participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "", options: [.caseInsensitive, .anchored])
            guard seen.insert(address.lowercased()).inserted else { return }
            let name = participant.name?.nilIfBlank ?? address
            result.append(EventAttendee(
                id: address.lowercased(), name: name, isOrganizer: isOrganizer, isCurrentUser: participant.isCurrentUser,
                status: isOrganizer ? "Organizer" : statusLabel(participant.participantStatus)
            ))
        }
        if let organizer = event.organizer { add(organizer, isOrganizer: true) }
        for attendee in event.attendees ?? [] { add(attendee, isOrganizer: false) }
        return result
    }

    private static func statusLabel(_ status: EKParticipantStatus) -> String? {
        switch status {
        case .accepted: "Accepted"
        case .declined: "Declined"
        case .tentative: "Maybe"
        case .pending: "No response"
        case .delegated: "Delegated"
        default: nil
        }
    }

    /// Moves an occurrence to `timing` (which may switch it between timed and all-day), keeping
    /// everything else. Returns the saved occurrence (its identifier changes with its start),
    /// or nil after setting `error`.
    @discardableResult
    func move(_ event: CalendarEvent, to timing: EventTiming, span: RecurrenceSpan = .thisEvent) -> CalendarEvent? {
        var draft = EventDraft(event: event)
        draft.start = timing.start
        draft.end = timing.end
        draft.isAllDay = timing.isAllDay
        return write(draft, span: span)
    }

    /// Creates a new event with `event`'s title, location, notes and calendar at `timing`.
    /// Duplicate, Paste and ⌥-drag use it. Uses the default calendar when `event`'s is
    /// read-only, or when `inDefaultCalendar` is set (a dragged invitation).
    @discardableResult
    func createCopy(of event: CalendarEvent, at timing: EventTiming, inDefaultCalendar: Bool = false) -> Bool {
        var draft = EventDraft(event: event)
        draft.original = nil
        draft.start = timing.start
        draft.end = timing.end
        draft.isAllDay = timing.isAllDay
        if inDefaultCalendar || calendar(withID: event.calendarID)?.allowsModifications != true {
            draft.calendarID = defaultCalendarID
        }
        return save(draft)
    }

    @discardableResult
    func delete(_ event: CalendarEvent, span: RecurrenceSpan = .thisEvent) -> Bool {
        guard let eventStore else {
            inMemoryEvents.removeAll { $0.id == event.id }
            revision += 1
            return true
        }
        guard let existing = ekEvent(for: event) else {
            error = StoreError(title: "Couldn't Delete Event", message: "The event no longer exists.")
            return false
        }
        do {
            try eventStore.remove(existing, span: span.ekSpan, commit: true)
            revision += 1
            return true
        } catch {
            eventStore.reset()
            self.error = StoreError(title: "Couldn't Delete Event", message: error.localizedDescription)
            revision += 1
            return false
        }
    }

    /// Resolves the exact occurrence. `event(withIdentifier:)` returns the first occurrence of a
    /// recurring series, so recurring events are looked up by their occurrence start instead.
    private func ekEvent(for event: CalendarEvent) -> EKEvent? {
        guard let eventStore, let identifier = event.eventIdentifier,
              let base = eventStore.event(withIdentifier: identifier) else { return nil }
        guard event.isRecurring else { return base }
        let predicate = eventStore.predicateForEvents(
            withStart: event.start.addingTimeInterval(-1),
            end: event.end.addingTimeInterval(1),
            calendars: base.calendar.map { [$0] }
        )
        return eventStore.events(matching: predicate).first {
            $0.eventIdentifier == identifier && $0.startDate == event.start
        }
    }

    /// All-day events are written from the start of the first to the start of the last day.
    private static func normalizedDates(isAllDay: Bool, start: Date, end: Date) -> (Date, Date) {
        let calendar = Calendar.autoupdatingCurrent
        if isAllDay {
            let first = calendar.startOfDay(for: start)
            return (first, max(first, calendar.startOfDay(for: end)))
        }
        return (start, max(end, start))
    }

    // MARK: In memory (previews)

    private func inMemoryDetails(for event: CalendarEvent) -> EventDetails? {
        guard let stored = inMemoryEvents.first(where: { $0.id == event.id }) else { return nil }
        return EventDetails(
            fields: EventFields(
                title: stored.title, isAllDay: stored.isAllDay, start: stored.start, end: stored.end,
                calendarID: stored.calendarID, location: stored.location ?? "", url: stored.url?.absoluteString ?? "",
                notes: stored.notes ?? ""),
            otherTimeZone: nil, attendees: [], isReadOnly: !stored.isEditable, canDelete: stored.isEditable,
            needsAnswer: false, externalID: nil, isRecurring: stored.isRecurring)
    }

    private func updateInMemory(_ event: CalendarEvent, to new: EventFields) -> Result<CalendarEvent, WriteError> {
        var draft = EventDraft(event: event)
        draft.title = new.title
        draft.isAllDay = new.isAllDay
        draft.start = new.start
        draft.end = new.end
        draft.calendarID = new.calendarID
        draft.location = new.location
        draft.notes = new.notes
        guard let saved = write(draft, span: .thisEvent) else { return .failure(WriteError(message: "Couldn’t save the change.")) }
        return .success(saved)
    }

    private func saveInMemory(_ draft: EventDraft, calendarID: String, start: Date, end: Date) -> CalendarEvent {
        let info = calendar(withID: calendarID)
        var storedEnd = end
        if draft.isAllDay {
            // Match EventKit, which reports all-day ends as the last second of the last day.
            let calendar = Calendar.autoupdatingCurrent
            storedEnd = calendar.date(byAdding: .day, value: 1, to: end)?.addingTimeInterval(-1) ?? end
        }
        let event = CalendarEvent(
            id: draft.original?.id ?? UUID().uuidString,
            eventIdentifier: draft.original?.eventIdentifier,
            title: draft.title,
            start: start,
            end: storedEnd,
            isAllDay: draft.isAllDay,
            calendarID: calendarID,
            calendarTitle: info?.title ?? "",
            color: info?.color ?? .gray,
            location: draft.location.nilIfBlank,
            notes: draft.notes.nilIfBlank,
            url: draft.original?.url,
            isRecurring: draft.original?.isRecurring ?? false,
            isEditable: true
        )
        inMemoryEvents.removeAll { $0.id == event.id }
        inMemoryEvents.append(event)
        revision += 1
        return event
    }
}

// MARK: Today

extension CalendarStore {
    /// Like `events(in:)`, with the URLs of each event's organizer and attendees (usually
    /// `mailto:`). For the Today view.
    func eventsWithParticipants(
        in interval: DateInterval
    ) -> [(event: CalendarEvent, participants: [(url: URL, isCurrentUser: Bool)])] {
        guard access == .granted else { return [] }
        guard let eventStore else { return events(in: interval).map { ($0, []) } }
        let calendars = eventStore.calendars(for: .event).filter { isVisible($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = eventStore.predicateForEvents(
            withStart: interval.start, end: interval.end, calendars: calendars
        )
        return eventStore.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
            .map { event in
                let people = [event.organizer].compactMap(\.self) + (event.attendees ?? [])
                return (Self.snapshot(event), people.map { ($0.url, $0.isCurrentUser) })
            }
    }
}

private extension RecurrenceSpan {
    var ekSpan: EKSpan {
        switch self {
        case .thisEvent: .thisEvent
        case .futureEvents: .futureEvents
        }
    }
}

// MARK: EventKit ↔ plain values

private extension EventRepeat {
    init(rule: EKRecurrenceRule) {
        let frequency: Frequency = switch rule.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        @unknown default: .daily
        }
        let end: End = if let recurrenceEnd = rule.recurrenceEnd {
            if let date = recurrenceEnd.endDate { .on(date) } else { .after(max(1, recurrenceEnd.occurrenceCount)) }
        } else {
            .never
        }
        self.init(
            frequency: frequency,
            interval: max(1, rule.interval),
            days: (rule.daysOfTheWeek ?? []).map { Day(weekday: $0.dayOfTheWeek.rawValue, ordinal: $0.weekNumber) },
            monthDays: (rule.daysOfTheMonth ?? []).map(\.intValue),
            months: (rule.monthsOfTheYear ?? []).map(\.intValue),
            setPositions: (rule.setPositions ?? []).map(\.intValue),
            end: end
        )
    }
}

private extension EKRecurrenceRule {
    convenience init(rule: EventRepeat) {
        let frequency: EKRecurrenceFrequency = switch rule.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        }
        let days = rule.days.compactMap { day -> EKRecurrenceDayOfWeek? in
            guard let weekday = EKWeekday(rawValue: day.weekday) else { return nil }
            return EKRecurrenceDayOfWeek(weekday, weekNumber: day.ordinal)
        }
        let end: EKRecurrenceEnd? = switch rule.end {
        case .never: nil
        case .on(let date): EKRecurrenceEnd(end: date)
        case .after(let count): EKRecurrenceEnd(occurrenceCount: count)
        }
        self.init(
            recurrenceWith: frequency, interval: max(1, rule.interval),
            daysOfTheWeek: days.isEmpty ? nil : days,
            daysOfTheMonth: rule.monthDays.isEmpty ? nil : rule.monthDays.map { NSNumber(value: $0) },
            monthsOfTheYear: rule.months.isEmpty ? nil : rule.months.map { NSNumber(value: $0) },
            weeksOfTheYear: nil, daysOfTheYear: nil,
            setPositions: rule.setPositions.isEmpty ? nil : rule.setPositions.map { NSNumber(value: $0) },
            end: end)
    }
}

private extension EventAlert {
    init(alarm: EKAlarm) {
        if let date = alarm.absoluteDate {
            self = .absolute(date)
        } else {
            self = .relative(alarm.relativeOffset)
        }
    }
}

private extension EKAlarm {
    convenience init(alert: EventAlert) {
        switch alert {
        case .relative(let offset): self.init(relativeOffset: offset)
        case .absolute(let date): self.init(absoluteDate: date)
        }
    }
}

fileprivate extension String {
    var nilIfBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
