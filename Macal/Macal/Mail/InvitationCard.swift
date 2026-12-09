import AppKit
import MacalKit
import SwiftUI

/// The invitation in a message, above its body: what, when (in the user's zone, and the
/// organizer's when it differs), where, who, the day around it from the user's calendars, and
/// the answer. Shows nothing for messages without an invitation.
struct InvitationCard: View {
    let message: MessageSummary

    @Environment(AppModel.self) private var model
    @State private var invitation: Invitation?
    @State private var status = InvitationStatus()
    @State private var calendarID: String?
    @State private var isChangingAnswer = false
    @State private var showsGuests = false
    @State private var isRemoved = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 0)
            if let invitation {
                Divider().padding(.horizontal, 20)
                card(invitation)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
            }
        }
        .task(id: message.id) { await load() }
    }

    // MARK: Loading

    private func load() async {
        invitation = nil
        status = InvitationStatus()
        isChangingAnswer = false
        showsGuests = false
        isRemoved = false
        errorText = nil
        guard let service = model.invitations, let found = await service.invitation(in: message) else { return }
        status = service.status(of: found)
        calendarID = status.calendarID ?? model.calendarStore.defaultCalendarID
        invitation = found
    }

    // MARK: Layout

    private var format: InvitationFormatting { InvitationFormatting() }

    private func card(_ invitation: Invitation) -> some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                heading(invitation)
                details(invitation)
                actions(invitation)
                if let errorText {
                    Text(errorText)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !invitation.isAllDay, invitation.kind == .request, let start = invitation.start(), let end = invitation.end() {
                timeStrip(invitation, start: start, end: end)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func heading(_ invitation: Invitation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if invitation.kind == .cancel {
                Text("Canceled")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.red)
            } else if status.isUpdate {
                Text("Updated")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(invitation.title.isEmpty ? "Untitled Event" : invitation.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if invitation.kind == .request {
                ForEach(status.changes, id: \.self) { change in
                    Text(format.changeText(change))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func details(_ invitation: Invitation) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 5) {
            if let start = invitation.start() {
                let end = invitation.end() ?? start
                row("clock") {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(format.timeText(start: start, end: end, isAllDay: invitation.isAllDay))
                        if let zone = invitation.organizerTimeZone() {
                            Text(format.organizerTimeText(start: start, end: end, zone: zone))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let repeats = invitation.recurrenceText() {
                row("repeat") { Text(repeats) }
            }
            if let location = invitation.event.location {
                row("mappin.and.ellipse") { Text(Self.linkified(location)) }
            }
            if let url = invitation.event.url, invitation.event.location?.contains(url.absoluteString) != true {
                row("link") { Link(url.absoluteString, destination: url) }
            }
            if let organizer = invitation.event.organizer {
                row("person") { person(organizer) }
            }
            let guests = invitation.event.attendees.filter { $0.address.address.lowercased() != invitation.event.organizer?.address.lowercased() }
            if !guests.isEmpty {
                row("person.2") { guestList(guests) }
            }
        }
        .font(.callout)
    }

    private func row(_ symbol: String, @ViewBuilder value: () -> some View) -> some View {
        GridRow {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            value()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func person(_ address: ICalAddress) -> some View {
        var text = AttributedString(address.name ?? address.address)
        if address.name != nil {
            var detail = AttributedString(" <\(address.address)>")
            detail.foregroundColor = .secondary
            text += detail
        }
        return Text(text)
    }

    @ViewBuilder
    private func guestList(_ guests: [ICalAttendee]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(showsGuests ? "Hide \(guestCount(guests))" : guestCount(guests)) {
                showsGuests.toggle()
            }
            .buttonStyle(.link)
            .foregroundStyle(.primary)
            .textSelection(.disabled)
            if showsGuests {
                ForEach(guests, id: \.address) { guest in
                    HStack(spacing: 6) {
                        person(guest.address)
                        if let answer = Self.answerLabel(guest.status) {
                            Text(answer).foregroundStyle(.secondary)
                        }
                        if guest.isOptional {
                            Text("Optional").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func guestCount(_ guests: [ICalAttendee]) -> String {
        guests.count == 1 ? "1 guest" : "\(guests.count) guests"
    }

    private static func answerLabel(_ status: ICalParticipationStatus?) -> String? {
        switch status {
        case .accepted: "Accepted"
        case .declined: "Declined"
        case .tentative: "Maybe"
        default: nil
        }
    }

    // MARK: Answer

    @ViewBuilder
    private func actions(_ invitation: Invitation) -> some View {
        Group {
            if invitation.kind == .cancel {
                cancelActions(invitation)
            } else if status.isOrganizer {
                EmptyView()
            } else if let answer = status.answer, !isChangingAnswer, !status.isNewerThanAnswer {
                HStack(spacing: 10) {
                    Text(format.answerText(answer))
                        .fontWeight(.semibold)
                    Button("Change") { isChangingAnswer = true }
                        .buttonStyle(.link)
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            } else {
                answerButtons(invitation)
            }
        }
        .textSelection(.disabled)
        .padding(.top, 2)
    }

    private func answerButtons(_ invitation: Invitation) -> some View {
        HStack(spacing: 8) {
            Button("Accept") { answer(.accept, invitation) }
                .buttonStyle(.borderedProminent)
            Button("Maybe") { answer(.maybe, invitation) }
            Button("Decline") { answer(.decline, invitation) }
            calendarPicker
                .padding(.leading, 6)
        }
    }

    @ViewBuilder
    private var calendarPicker: some View {
        let store = model.calendarStore
        let calendars = store.writableCalendars
        if store.access == .granted, !calendars.isEmpty {
            Menu {
                ForEach(calendars) { calendar in
                    Button {
                        calendarID = calendar.id
                    } label: {
                        if calendar.id == calendarID {
                            Label(calendar.title, systemImage: "checkmark")
                        } else {
                            Text(calendar.title)
                        }
                    }
                }
            } label: {
                Label(store.calendar(withID: calendarID ?? "")?.title ?? "Calendar", systemImage: "calendar")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help("The calendar the event goes to")
        }
    }

    private func answer(_ answer: InvitationReply.Answer, _ invitation: Invitation) {
        guard let service = model.invitations else { return }
        errorText = nil
        isChangingAnswer = false
        status.answer = answer
        status.answeredElsewhere = false
        status.isNewerThanAnswer = false

        if let failure = model.applyInvitationAnswerToCalendar(answer, invitation: invitation, calendarID: calendarID) {
            errorText = failure
        }

        let message = message
        Task {
            do {
                try await service.answer(answer, to: invitation, in: message)
            } catch {
                errorText = "Couldn’t send your answer. \(error.localizedDescription)"
                status = service.status(of: invitation)
            }
        }
    }

    // MARK: Canceled

    @ViewBuilder
    private func cancelActions(_ invitation: Invitation) -> some View {
        let store = model.calendarStore
        let record = model.invitations?.records.record(for: invitation.key)
        let series = model.invitations?.records.record(for: InvitationKey(uid: invitation.event.uid, recurrenceID: nil, sequence: 0))
        if isRemoved {
            Text("Removed from Calendar")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if store.hasCanceledInvitationEvent(invitation, copy: record?.calendarCopy, seriesCopy: series?.calendarCopy) {
            Button("Remove from Calendar") {
                do {
                    try store.removeCanceledInvitation(invitation, copy: record?.calendarCopy, seriesCopy: series?.calendarCopy)
                    model.invitations?.records.setCalendar(nil, copy: nil, for: invitation.key)
                    isRemoved = true
                } catch {
                    errorText = "Couldn’t remove the event. \(error.localizedDescription)"
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    // MARK: Time strip

    @ViewBuilder
    private func timeStrip(_ invitation: Invitation, start: Date, end: Date) -> some View {
        let store = model.calendarStore
        let window = InvitationTimeline.window(start: start, end: end, calendar: .autoupdatingCurrent)
        let record = model.invitations?.records.record(for: invitation.key)
        let series = model.invitations?.records.record(for: InvitationKey(uid: invitation.event.uid, recurrenceID: nil, sequence: 0))
        let copies = [record?.calendarCopy, series?.calendarCopy].compactMap(\.self)
        // Reads `revision` so the strip redraws when the calendars change.
        if store.revision >= 0, let events = store.invitationDayEvents(in: window, invitation: invitation, copies: copies) {
            InvitationTimeStrip(window: window, events: events, start: start, end: end)
                .textSelection(.disabled)
        }
    }

    // MARK: Helpers

    /// The text with URLs (meeting links in locations) clickable.
    static func linkified(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, range: range) {
            guard let url = match.url, let textRange = Range(match.range, in: text),
                  let lower = AttributedString.Index(textRange.lowerBound, within: result),
                  let upper = AttributedString.Index(textRange.upperBound, within: result) else { continue }
            result[lower..<upper].link = url
        }
        return result
    }
}

/// The hours around an invitation with the user's events as gray blocks and the invitation
/// outlined over them, so a conflict shows as overlap.
private struct InvitationTimeStrip: View {
    let window: DateInterval
    let events: [CalendarEvent]
    let start: Date
    let end: Date

    private let height: CGFloat = 168
    private let width: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                hourLines
                ForEach(events) { event in
                    block(from: event.start, to: event.end)
                        .fill(Color.secondary.opacity(0.22))
                        .overlay(alignment: .topLeading) { label(event.displayTitle, from: event.start, to: event.end) }
                        .padding(.leading, 34)
                }
                block(from: start, to: end)
                    .strokeBorder(Color.primary, lineWidth: 1.5)
                    .padding(.leading, 34)
            }
            .frame(width: width, height: height)
            .clipped()
            if let conflict = conflicts.first {
                Text(conflicts.count == 1 ? "Overlaps \(conflict.displayTitle)" : "Overlaps \(conflicts.count) events")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(width: width, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(conflicts.isEmpty ? "No other events at this time" : "Overlaps \(conflicts.map(\.displayTitle).joined(separator: ", "))")
    }

    private var conflicts: [CalendarEvent] {
        events.filter { InvitationTimeline.overlaps($0.start, $0.end, start, end) }
    }

    private var hourLines: some View {
        let hours = Array(stride(from: window.start, through: window.end, by: 3600))
        return ZStack(alignment: .topLeading) {
            ForEach(hours, id: \.self) { hour in
                HStack(spacing: 4) {
                    Text(hour.formatted(.dateTime.hour()))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, alignment: .trailing)
                    Divider()
                }
                .frame(height: 12)
                .offset(y: y(of: hour) - 6)
            }
        }
    }

    /// Leaves room above the first and below the last hour label.
    private func y(of date: Date) -> CGFloat {
        6 + CGFloat(InvitationTimeline.fraction(of: date, in: window)) * (height - 12)
    }

    private func block(from start: Date, to end: Date) -> some InsettableShape {
        let top = y(of: start)
        let bottom = max(top + 6, y(of: end))
        return BlockShape(top: top, height: bottom - top)
    }

    @ViewBuilder
    private func label(_ title: String, from start: Date, to end: Date) -> some View {
        let top = y(of: start)
        if y(of: end) - top >= 16 {
            Text(title)
                .font(.caption2)
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.top, top + 2)
        }
    }
}

/// A rounded rectangle at a vertical offset, full width.
private struct BlockShape: InsettableShape {
    var top: CGFloat
    var height: CGFloat
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let frame = CGRect(x: rect.minX, y: top, width: rect.width, height: height).insetBy(dx: inset, dy: inset)
        return Path(roundedRect: frame, cornerRadius: 4)
    }

    func inset(by amount: CGFloat) -> BlockShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}
