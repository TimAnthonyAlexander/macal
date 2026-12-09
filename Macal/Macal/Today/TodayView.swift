import MacalKit
import SwiftUI

/// Today's agenda on the left; on the right, recent mail from the people in today's events and
/// the invitations still waiting for an answer. Arrow keys move between rows and columns,
/// Return opens one; a click opens it too.
struct TodayView: View {
    let store: CalendarStore

    @Environment(AppModel.self) private var model
    @State private var now = Date.now
    @State private var agenda: [AgendaEntry] = []
    @State private var tomorrow: CalendarEvent?
    @State private var hasLoadedEvents = false
    @State private var peopleMessages: [MessageSummary] = []
    @State private var invitations: [MessageSummary] = []
    /// False until the invitation list's first result, so the right column can say it is
    /// still looking instead of looking empty.
    @State private var hasLoadedInvitations = false
    @State private var highlighted: String?
    @FocusState private var isFocused: Bool

    /// How far back mail from today's people reaches.
    static let peopleMailDays = 14
    static let peopleMailLimit = 200

    /// One of today's events with the addresses of its people (the user left out).
    struct AgendaEntry: Identifiable {
        let event: CalendarEvent
        let addresses: Set<String>
        var id: String { event.id }
    }

    private struct LoadKey: Equatable {
        let revision: Int
        let access: CalendarStore.Access
        let day: Date
        let showsTomorrow: Bool
        let ownAddresses: [String]
    }

    private var calendar: Calendar { .autoupdatingCurrent }
    private var today: DateInterval { TodayAgenda.day(of: now, calendar: calendar) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollViewReader { proxy in
                columns
                    .onChange(of: highlighted) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
            }
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return]) { press in
            handleKey(press.key)
        }
        .onAppear { isFocused = true }
        .ignoresSafeArea(.container, edges: model.isSidebarVisible ? .top : [])
        .task { await tick() }
        .task(id: loadKey) { loadEvents() }
        .task(id: peopleAddresses) { await observePeopleMail() }
        .task { await observeInvitations() }
    }

    // MARK: Layout

    /// The title and date, in the toolbar band level with the window buttons, with the same
    /// margins as the mail list title.
    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Today")
                .font(.title2.weight(.semibold))
            Text(now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(.title3)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 20)
        .padding(.top, model.isSidebarVisible ? 22 : 14)
        .padding(.bottom, 8)
    }

    /// Two columns whenever there is calendar access, so nothing jumps when the mail side
    /// arrives a moment after the agenda.
    @ViewBuilder
    private var columns: some View {
        if store.access != .granted && !hasRightColumn {
            accessRequest
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 0) {
                ScrollView { agendaColumn.padding(.horizontal, 12).padding(.bottom, 16) }
                    .frame(width: 360)
                Divider()
                ScrollView { mailColumn.padding(.horizontal, 12).padding(.bottom, 16) }
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var agendaColumn: some View {
        if store.access != .granted {
            accessRequest
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
        } else if hasLoadedEvents {
            LazyVStack(alignment: .leading, spacing: 0) {
                if agenda.isEmpty {
                    Text("Nothing on your calendar today.")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
                let next = nextEventID
                ForEach(agenda) { entry in
                    eventRow(
                        entry.event, rowID: Self.eventRowID(entry.id), opensOn: today.start,
                        isNext: entry.id == next
                    )
                }
                if let note = agendaNote {
                    Text(note)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
                if let tomorrow {
                    SectionTitle(text: "Tomorrow")
                    eventRow(
                        tomorrow, rowID: Self.tomorrowRowID(tomorrow.id),
                        opensOn: TodayAgenda.dayAfter(now, calendar: calendar).start, isNext: false
                    )
                }
            }
        }
    }

    private var mailColumn: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            let groups = meetingGroups
            if !groups.isEmpty {
                SectionTitle(text: "From people you're meeting", isFirst: true)
                ForEach(groups, id: \.eventID) { group in
                    if let event = agenda.first(where: { $0.id == group.eventID })?.event {
                        Text(event.displayTitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.top, 10)
                            .padding(.bottom, 2)
                    }
                    messageRows(group.messages, prefix: "people:\(group.eventID)")
                }
            }
            if !invitations.isEmpty {
                SectionTitle(text: "Unanswered invitations", isFirst: groups.isEmpty)
                invitationRows
            }
            if groups.isEmpty && invitations.isEmpty {
                if hasLoadedInvitations {
                    Text(quietMailNote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking for invitations…")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    /// Under the events: says the rest of the day is free, so a short list reads as a quiet
    /// day and not as something missing.
    private var agendaNote: String? {
        guard !agenda.isEmpty else { return nil }
        let timed = agenda.filter { !$0.event.belongsInAllDayRow }
        if timed.isEmpty { return "No meetings today." }
        if timed.allSatisfy({ $0.event.end <= now }) { return "Nothing else today." }
        return nil
    }

    private var quietMailNote: String {
        peopleAddresses.isEmpty
            ? "No invitations waiting for an answer."
            : "No invitations waiting, and no recent mail from the people you're meeting."
    }

    /// Unanswered invitations as the event they are about: title, time, organizer.
    private var invitationRows: some View {
        ForEach(Array(invitations.enumerated()), id: \.element.id) { index, message in
            if index > 0 {
                Divider().padding(.leading, 8)
            }
            let rowID = "invitation:\(message.id)"
            Button {
                model.open(message)
            } label: {
                InvitationRow(message: message, service: model.invitations)
            }
            .buttonStyle(TodayRowStyle(isHighlighted: isFocused && highlighted == rowID))
            .id(rowID)
        }
    }

    private var accessRequest: some View {
        VStack(spacing: 12) {
            Text("Allow calendar access to see today's events here.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Allow Calendar Access") {
                if store.access == .notDetermined {
                    Task { await store.requestAccess() }
                } else {
                    store.openPrivacySettings()
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: 300)
        .padding(24)
    }

    // MARK: Rows

    private func eventRow(_ event: CalendarEvent, rowID: String, opensOn day: Date, isNext: Bool) -> some View {
        Button {
            open(event, on: day)
        } label: {
            AgendaRow(
                event: event,
                isNext: isNext,
                relative: isNext ? TodayAgenda.relativeLabel(for: Self.slot(event), now: now) : nil,
                isOver: !event.belongsInAllDayRow && event.end <= now
            )
        }
        .buttonStyle(TodayRowStyle(isHighlighted: isFocused && highlighted == rowID))
        .id(rowID)
    }

    private func messageRows(_ messages: [MessageSummary], prefix: String) -> some View {
        ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
            if index > 0 {
                Divider().padding(.leading, 8 + MessageRow.gutterWidth + 6)
            }
            let rowID = "\(prefix):\(message.id)"
            Button {
                model.open(message)
            } label: {
                MessageRow(
                    message: message,
                    accountLabel: model.accounts.count > 1
                        ? model.account(withID: message.accountID).map { AccountLabel.short(for: $0.emailAddress) }
                        : nil
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(TodayRowStyle(isHighlighted: isFocused && highlighted == rowID))
            .id(rowID)
        }
    }

    // MARK: Data

    private var loadKey: LoadKey {
        LoadKey(
            revision: store.revision,
            access: store.access,
            day: today.start,
            showsTomorrow: TodayAgenda.showsTomorrow(at: now, calendar: calendar),
            ownAddresses: model.accounts.map(\.emailAddress)
        )
    }

    private func loadEvents() {
        guard store.access == .granted else {
            agenda = []
            tomorrow = nil
            hasLoadedEvents = false
            return
        }
        let own = Set(model.accounts.map(\.emailAddress))
        let entries = store.eventsWithParticipants(in: today).map { item in
            AgendaEntry(
                event: item.event,
                addresses: MeetingPeople.addresses(
                    of: item.participants.map { MeetingParticipant(url: $0.url, isCurrentUser: $0.isCurrentUser) },
                    excluding: own
                )
            )
        }
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        agenda = TodayAgenda.ordered(entries.map { Self.slot($0.event) }).compactMap { byID[$0.id] }

        let tomorrowEvents = TodayAgenda.showsTomorrow(at: now, calendar: calendar)
            ? store.events(in: TodayAgenda.dayAfter(now, calendar: calendar))
            : []
        let first = TodayAgenda.tomorrowFirst(in: tomorrowEvents.map(Self.slot), now: now, calendar: calendar)
        tomorrow = first.flatMap { slot in tomorrowEvents.first { $0.id == slot.id } }
        hasLoadedEvents = true
    }

    /// Everyone in today's events, for the mail query.
    private var peopleAddresses: Set<String> {
        agenda.reduce(into: Set<String>()) { $0.formUnion($1.addresses) }
    }

    private func observePeopleMail() async {
        let addresses = peopleAddresses
        guard !addresses.isEmpty,
              let since = calendar.date(byAdding: .day, value: -Self.peopleMailDays, to: today.start) else {
            peopleMessages = []
            return
        }
        for await messages in model.library.messages(
            fromAddresses: addresses, since: since, limit: Self.peopleMailLimit
        ) {
            peopleMessages = messages
        }
    }

    private func observeInvitations() async {
        let source: any UnansweredInvitationsSource = model.invitations ?? NoUnansweredInvitations()
        for await list in source.unansweredInvitations() {
            invitations = list
            hasLoadedInvitations = true
        }
    }

    /// Messages from today's people under their first event; invitations listed below are
    /// left out here so no message shows twice.
    private var meetingGroups: [(eventID: String, messages: [MessageSummary])] {
        let invitationIDs = Set(invitations.map(\.id))
        return MeetingPeople.group(
            peopleMessages.filter { !invitationIDs.contains($0.id) },
            by: agenda.map { (id: $0.id, addresses: $0.addresses) }
        )
    }

    private var hasRightColumn: Bool {
        !invitations.isEmpty || !meetingGroups.isEmpty
    }

    private var nextEventID: String? {
        TodayAgenda.next(in: agenda.map { Self.slot($0.event) }, now: now)?.id
    }

    /// Keeps "in 25 min" current and rolls over to the next day at midnight.
    private func tick() async {
        while !Task.isCancelled {
            now = .now
            let seconds = 60 - Double(calendar.component(.second, from: now))
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    private static func slot(_ event: CalendarEvent) -> AgendaSlot {
        AgendaSlot(id: event.id, start: event.start, end: event.end, isAllDay: event.belongsInAllDayRow)
    }

    // MARK: Actions and keyboard

    private func open(_ event: CalendarEvent, on day: Date) {
        model.palette.request(.dayView(max(event.start, day)))
        model.selection = .calendar
    }

    private static func eventRowID(_ id: String) -> String { "event:\(id)" }
    private static func tomorrowRowID(_ id: String) -> String { "tomorrow:\(id)" }

    /// Row ids per column, in display order.
    private var rowColumns: [[String]] {
        let left = store.access == .granted
            ? agenda.map { Self.eventRowID($0.id) } + (tomorrow.map { [Self.tomorrowRowID($0.id)] } ?? [])
            : []
        let right = meetingGroups.flatMap { group in group.messages.map { "people:\(group.eventID):\($0.id)" } }
            + invitations.map { "invitation:\($0.id)" }
        return [left, right]
    }

    private func handleKey(_ key: KeyEquivalent) -> KeyPress.Result {
        let move: TodayNavigation.Move
        switch key {
        case .upArrow: move = .up
        case .downArrow: move = .down
        case .leftArrow: move = .left
        case .rightArrow: move = .right
        case .return:
            return openHighlighted() ? .handled : .ignored
        default:
            return .ignored
        }
        guard let target = TodayNavigation.target(after: move, from: highlighted, columns: rowColumns) else {
            return .ignored
        }
        highlighted = target
        return .handled
    }

    private func openHighlighted() -> Bool {
        guard let id = highlighted else { return false }
        if let entry = agenda.first(where: { Self.eventRowID($0.id) == id }) {
            open(entry.event, on: today.start)
        } else if let tomorrow, Self.tomorrowRowID(tomorrow.id) == id {
            open(tomorrow, on: TodayAgenda.dayAfter(now, calendar: calendar).start)
        } else if let message = invitations.first(where: { "invitation:\($0.id)" == id })
            ?? meetingGroups.lazy.compactMap({ group in
                group.messages.first { "people:\(group.eventID):\($0.id)" == id }
            }).first {
            model.open(message)
        } else {
            return false
        }
        return true
    }
}

/// One event: the calendar's color, the title (semibold for the next event), the time and
/// place, and "in 25 min" or "now" for the next event. Events that are over read secondary.
private struct AgendaRow: View {
    let event: CalendarEvent
    let isNext: Bool
    let relative: String?
    let isOver: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(event.color)
                .frame(width: 8, height: 8)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.displayTitle)
                    .fontWeight(isNext ? .semibold : .regular)
                    .foregroundStyle(isOver ? .secondary : .primary)
                    .lineLimit(2)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let relative {
                Text(relative)
                    .font(.callout)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let time = event.belongsInAllDayRow
            ? "All day"
            : (event.start..<max(event.end, event.start)).formatted(.interval.hour().minute())
        return [time, event.location].compactMap(\.self).joined(separator: " · ")
    }
}

/// An unanswered invitation as its event: the title, then the date and time and who invited.
/// Shows the message subject until the invitation is read.
private struct InvitationRow: View {
    let message: MessageSummary
    let service: InvitationService?

    @State private var invitation: Invitation?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .lineLimit(1)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: message.id) {
            invitation = await service?.invitation(in: message)
        }
    }

    private var title: String {
        if let invitation, !invitation.title.isEmpty { return invitation.title }
        return message.subject.isEmpty ? "No Subject" : message.subject
    }

    private var detail: String {
        let organizer = invitation?.event.organizer.map { $0.name ?? $0.address }
            ?? message.from.first.map { $0.name ?? $0.address }
        guard let invitation, let start = invitation.start() else {
            return organizer ?? ""
        }
        let time: String
        if invitation.isAllDay {
            time = start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
        } else if let end = invitation.end(), end > start {
            time = (start..<end).formatted(.interval.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
        } else {
            time = start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
        }
        return [time, organizer].compactMap(\.self).joined(separator: " · ")
    }
}

/// A small heading over a group of rows.
private struct SectionTitle: View {
    let text: String
    var isFirst = false

    var body: some View {
        Text(text)
            .font(.headline)
            .padding(.horizontal, 8)
            .padding(.top, isFirst ? 6 : 22)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A full-width row: neutral gray on hover, a darker gray while pressed, and the keyboard
/// focus ring around the row the arrow keys moved to.
private struct TodayRowStyle: ButtonStyle {
    let isHighlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, isHighlighted: isHighlighted)
    }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        let isHighlighted: Bool
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.09 : (isHovered ? 0.05 : 0)))
                }
                .overlay {
                    if isHighlighted {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                    }
                }
                .onHover { isHovered = $0 }
        }
    }
}
