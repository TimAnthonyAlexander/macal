import AppKit
import MacalKit
import SwiftUI

/// The one event view, for reading and editing a whole event in place (Apple Calendar's
/// event popover). Every field saves on its own: text on Return or when it loses focus,
/// menus, toggles and pickers on change. A change to a repeating event waits for "This Event
/// Only / All Future Events", asked in place; Esc takes it back. Read-only events (read-only
/// calendars, invitations someone else organizes) show the same rows as plain text.
struct EventView: View {
    let event: CalendarEvent
    /// Focuses the title with its text selected, for a just-created event.
    var selectsTitle = false
    /// The event was saved; its identifier and start may have changed.
    var onSaved: (CalendarEvent) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// A text field gained or lost focus, so the calendar's ⌘-arrow shortcuts can step aside.
    var onEditingText: (Bool) -> Void = { _ in }

    @Environment(AppModel.self) private var model

    /// The occurrence written to; follows saves, which can change its identifier and start.
    @State private var current: CalendarEvent?
    @State private var details: EventDetails?
    /// What EventKit has.
    @State private var saved: EventFields?
    /// What the view shows: `saved` plus changes waiting for the repeating-event question.
    @State private var draft: EventFields?
    @State private var isGone = false

    @State private var titleText = ""
    @State private var locationText = ""
    @State private var urlText = ""
    @State private var notesText = ""
    @FocusState private var focus: Field?

    @State private var customRepeat: CustomRepeat?
    @State private var confirmsDelete = false
    @State private var errorText: String?
    @State private var showsAllAttendees = false
    @State private var invitation: (message: MessageSummary, invitation: Invitation)?
    @State private var answer: InvitationReply.Answer?

    private enum Field: Hashable {
        case title, location, url, notes
    }

    private var store: CalendarStore { model.calendarStore }
    private var calendar: Calendar { .autoupdatingCurrent }
    private let labelWidth: CGFloat = 76
    private static let attendeeLimit = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let details, let draft {
                content(details, draft)
            } else if isGone {
                Text("This event no longer exists.")
                    .foregroundStyle(.secondary)
                    .padding(16)
            } else {
                Color.clear.frame(height: 60)
            }
        }
        .frame(width: 340, alignment: .leading)
        .onAppear {
            load(event)
            if selectsTitle {
                Task { @MainActor in focus = .title }
            }
        }
        .onChange(of: event) { _, new in adopt(new) }
        .onChange(of: focus) {
            commitTexts()
            onEditingText(focus != nil)
        }
        .onExitCommand {
            if pendingSpans != nil || confirmsDelete {
                revert()
            } else {
                onClose()
            }
        }
        .onDisappear {
            commitTexts()
            onEditingText(false)
        }
        .task(id: details?.needsAnswer == true ? details?.externalID : nil) { await findInvitation() }
    }

    // MARK: Layout

    private func content(_ details: EventDetails, _ draft: EventFields) -> some View {
        let editable = !details.isReadOnly
        return VStack(alignment: .leading, spacing: 14) {
            title(editable: editable, draft: draft)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 9) {
                timingRows(details, draft, editable: editable)
                repeatRows(draft, editable: editable)
                alertRow(draft, editable: editable)
                calendarRow(draft, editable: editable)
                textRow("mappin.and.ellipse", "Location", text: $locationText, field: .location, value: draft.location, editable: editable)
                urlRow(draft, editable: editable)
                attendeeRow(details)
            }

            notes(draft, editable: editable)
            answerRow(details)

            if let spans = pendingSpans {
                spanQuestion(spans)
            }
            if let errorText {
                Text(errorText)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if details.canDelete {
                deleteRow(details)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func title(editable: Bool, draft: EventFields) -> some View {
        if editable {
            TextField("Title", text: $titleText, prompt: Text("New Event"))
                .textFieldStyle(.plain)
                .font(.title3.weight(.semibold))
                .focused($focus, equals: .title)
                .onSubmit { commitTexts() }
        } else {
            Text(draft.title.isEmpty ? "New Event" : draft.title)
                .font(.title3.weight(.semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func label(_ symbol: String?, _ text: String) -> some View {
        HStack(spacing: 6) {
            Group {
                if let symbol {
                    Image(systemName: symbol)
                } else {
                    Color.clear
                }
            }
            .frame(width: 16)
            .accessibilityHidden(true)
            Text(text)
        }
        .foregroundStyle(.secondary)
        .frame(width: labelWidth, alignment: .leading)
    }

    // MARK: When

    @ViewBuilder
    private func timingRows(_ details: EventDetails, _ draft: EventFields, editable: Bool) -> some View {
        if editable {
            GridRow {
                label("clock", "All-day")
                Toggle("All-day", isOn: Binding(
                    get: { draft.isAllDay },
                    set: { setTiming(draft.timing.settingAllDay($0, calendar: calendar)) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
            }
            GridRow {
                label(nil, "Starts")
                datePicker(Binding(
                    get: { draft.start },
                    set: { setTiming(draft.timing.movingStart(to: $0, calendar: calendar)) }
                ), allDay: draft.isAllDay, from: nil)
            }
            GridRow {
                label(nil, "Ends")
                datePicker(Binding(
                    get: { draft.end },
                    set: { setTiming(draft.timing.settingEnd($0, calendar: calendar)) }
                ), allDay: draft.isAllDay, from: draft.start)
            }
        } else {
            GridRow {
                label("clock", "When")
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(whenLines(draft), id: \.self) { Text($0) }
                }
                .textSelection(.enabled)
            }
        }
        if let zone = details.otherTimeZone, !draft.isAllDay {
            GridRow {
                label(nil, "")
                Text(zoneText(draft, zone: zone))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func datePicker(_ selection: Binding<Date>, allDay: Bool, from start: Date?) -> some View {
        Group {
            if let start {
                DatePicker("", selection: selection, in: start..., displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            } else {
                DatePicker("", selection: selection, displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            }
        }
        .labelsHidden()
        .datePickerStyle(.field)
        .fixedSize()
    }

    /// The event's times in its own zone: "9:00 – 10:00 AM Pacific Time".
    private func zoneText(_ draft: EventFields, zone: TimeZone) -> String {
        var style = Date.IntervalFormatStyle(date: .omitted, time: .shortened)
        style.timeZone = zone
        let name = zone.localizedName(for: .generic, locale: .autoupdatingCurrent) ?? zone.identifier
        return "\((draft.start..<max(draft.start, draft.end)).formatted(style)) \(name)"
    }

    private func whenLines(_ draft: EventFields) -> [String] {
        let timing = draft.timing
        let first = calendar.startOfDay(for: timing.start)
        let last = calendar.startOfDay(for: max(timing.start, timing.end.addingTimeInterval(-1)))
        if timing.isAllDay {
            if first == last {
                return [timing.start.formatted(.dateTime.weekday(.wide).month(.wide).day().year()), "All day"]
            }
            return [(first..<last).formatted(.interval.month(.abbreviated).day().year()), "All day"]
        }
        if first == last {
            return [
                timing.start.formatted(.dateTime.weekday(.wide).month(.wide).day().year()),
                (timing.start..<timing.end).formatted(.interval.hour().minute()),
            ]
        }
        return [(timing.start..<timing.end).formatted(.interval.month(.abbreviated).day().hour().minute())]
    }

    // MARK: Repeat

    @ViewBuilder
    private func repeatRows(_ draft: EventFields, editable: Bool) -> some View {
        let choice = RepeatChoice(draft.repeatRule)
        let text = choice == .custom ? (draft.repeatRule?.describe() ?? "Custom") : choice.label
        if editable {
            GridRow {
                label("repeat", "Repeat")
                Menu {
                    ForEach(RepeatChoice.allCases) { item in
                        if item == .custom { Divider() }
                        Toggle(item.label, isOn: Binding(
                            get: { item == choice },
                            set: { _ in chooseRepeat(item) }
                        ))
                    }
                } label: {
                    Text(text)
                }
                .quietMenu()
            }
            if let form = customRepeat {
                GridRow {
                    label(nil, "")
                    customRepeatForm(form)
                }
            }
        } else if draft.repeatRule != nil {
            GridRow {
                label("repeat", "Repeat")
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func customRepeatForm(_ form: CustomRepeat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Stepper(value: customBinding(\.interval), in: CustomRepeat.intervalRange) {
                    Text(form.interval == 1 ? "Every" : "Every \(form.interval)")
                        .monospacedDigit()
                }
                Menu {
                    ForEach(EventRepeat.Frequency.allCases, id: \.self) { frequency in
                        Toggle(frequency.unit(plural: form.interval != 1), isOn: Binding(
                            get: { form.frequency == frequency },
                            set: { _ in customBinding(\.frequency).wrappedValue = frequency }
                        ))
                    }
                } label: {
                    Text(form.frequency.unit(plural: form.interval != 1))
                }
                .quietMenu()
            }
            if form.frequency == .weekly {
                weekdayPicker(form)
            }
            HStack(spacing: 6) {
                Text("Ends").foregroundStyle(.secondary)
                Menu {
                    ForEach(CustomRepeat.EndKind.allCases) { kind in
                        Toggle(kind.label, isOn: Binding(
                            get: { form.endKind == kind },
                            set: { _ in customBinding(\.endKind).wrappedValue = kind }
                        ))
                    }
                } label: {
                    Text(form.endKind.label)
                }
                .quietMenu()
                switch form.endKind {
                case .never:
                    EmptyView()
                case .onDate:
                    DatePicker("", selection: customBinding(\.endDate), displayedComponents: [.date])
                        .labelsHidden()
                        .datePickerStyle(.field)
                        .fixedSize()
                case .afterCount:
                    Stepper(value: customBinding(\.count), in: CustomRepeat.countRange) {
                        Text(form.count == 1 ? "1 time" : "\(form.count) times").monospacedDigit()
                    }
                }
            }
        }
    }

    /// One toggle per weekday, in the order of the user's week. Selected days get a neutral fill.
    private func weekdayPicker(_ form: CustomRepeat) -> some View {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let names = calendar.standaloneWeekdaySymbols
        let order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
        return HStack(spacing: 3) {
            ForEach(order, id: \.self) { weekday in
                let isOn = form.weekdays.contains(weekday)
                Button {
                    var days = form.weekdays
                    if isOn { days.remove(weekday) } else { days.insert(weekday) }
                    customBinding(\.weekdays).wrappedValue = days
                } label: {
                    Text(symbols[weekday - 1])
                        .font(.callout.weight(isOn ? .semibold : .regular))
                        .frame(width: 24, height: 22)
                        .background {
                            if isOn {
                                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.quaternary)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(names[weekday - 1])
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }

    // MARK: Alerts, calendar, location, URL

    @ViewBuilder
    private func alertRow(_ draft: EventFields, editable: Bool) -> some View {
        if editable {
            GridRow {
                label("bell", "Alert")
                Menu {
                    Toggle("None", isOn: Binding(get: { draft.alerts.isEmpty }, set: { _ in setAlerts([]) }))
                    Divider()
                    ForEach(AlertChoice.allCases) { choice in
                        Toggle(choice.label, isOn: Binding(
                            get: { EventAlerts.contains(choice, in: draft.alerts) },
                            set: { _ in setAlerts(EventAlerts.toggling(choice, in: draft.alerts)) }
                        ))
                    }
                } label: {
                    Text(EventAlerts.summary(draft.alerts))
                }
                .quietMenu()
            }
        } else if !draft.alerts.isEmpty {
            GridRow {
                label("bell", "Alert")
                Text(EventAlerts.summary(draft.alerts)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func calendarRow(_ draft: EventFields, editable: Bool) -> some View {
        let info = store.calendar(withID: draft.calendarID)
        GridRow {
            label("calendar", "Calendar")
            HStack(spacing: 6) {
                CalendarColorBar(color: info?.color ?? .gray, height: 12)
                if editable {
                    Menu {
                        ForEach(writableGroups) { group in
                            Section(group.title) {
                                ForEach(group.calendars) { calendar in
                                    Toggle(calendar.title, isOn: Binding(
                                        get: { calendar.id == draft.calendarID },
                                        set: { _ in setCalendar(calendar.id) }
                                    ))
                                }
                            }
                        }
                    } label: {
                        Text(info?.title ?? "Calendar")
                    }
                    .quietMenu()
                } else {
                    Text(info?.title ?? current?.calendarTitle ?? "")
                }
            }
        }
    }

    private var writableGroups: [CalendarSourceGroup] {
        store.sourceGroups.compactMap { group in
            let calendars = group.calendars.filter(\.allowsModifications)
            guard !calendars.isEmpty else { return nil }
            return CalendarSourceGroup(id: group.id, title: group.title, typeName: group.typeName, calendars: calendars)
        }
    }

    @ViewBuilder
    private func textRow(
        _ symbol: String, _ title: String, text: Binding<String>, field: Field, value: String, editable: Bool
    ) -> some View {
        if editable {
            GridRow {
                label(symbol, title)
                TextField(title, text: text, prompt: Text("Add \(title.lowercased())"))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .focused($focus, equals: field)
                    .onSubmit { commitTexts() }
            }
        } else if !value.isEmpty {
            GridRow {
                label(symbol, title)
                Text(InvitationCard.linkified(value))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func urlRow(_ draft: EventFields, editable: Bool) -> some View {
        let link: URL? = if case .url(let url) = EventURL(parsing: draft.url) { url } else { nil }
        if editable {
            GridRow {
                label("link", "URL")
                HStack(spacing: 4) {
                    TextField("URL", text: $urlText, prompt: Text("Add URL"))
                        .textFieldStyle(.plain)
                        .labelsHidden()
                        .focused($focus, equals: .url)
                        .onSubmit { commitTexts() }
                    if let link, focus != .url {
                        Link(destination: link) {
                            Image(systemName: "arrow.up.right")
                        }
                        .foregroundStyle(.secondary)
                        .help("Open URL")
                        .accessibilityLabel("Open URL")
                    }
                }
            }
        } else if let link {
            GridRow {
                label("link", "URL")
                Link(link.absoluteString, destination: link)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: Invitees

    @ViewBuilder
    private func attendeeRow(_ details: EventDetails) -> some View {
        if !details.attendees.isEmpty {
            let attendees = details.attendees
            let shown = showsAllAttendees ? attendees : Array(attendees.prefix(Self.attendeeLimit))
            GridRow {
                label("person.2", "Invitees")
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(shown) { attendee in
                        HStack(spacing: 6) {
                            Text(attendee.isCurrentUser ? "\(attendee.name) (you)" : attendee.name)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if let status = attendee.status {
                                Text(status)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                    }
                    if attendees.count > Self.attendeeLimit {
                        Button(showsAllAttendees ? "Show fewer" : "Show all \(attendees.count)") {
                            showsAllAttendees.toggle()
                        }
                        .buttonStyle(.link)
                        .foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
            }
        }
    }

    // MARK: Notes

    @ViewBuilder
    private func notes(_ draft: EventFields, editable: Bool) -> some View {
        if editable {
            TextEditor(text: $notesText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused($focus, equals: .notes)
                .frame(height: notesHeight)
                .overlay(alignment: .topLeading) {
                    if notesText.isEmpty && focus != .notes {
                        Text("Add notes")
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, -5)
                .accessibilityLabel("Notes")
        } else if !draft.notes.isEmpty {
            ScrollView {
                Text(InvitationCard.linkified(draft.notes))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Grows with the text, from two lines to about eight.
    private var notesHeight: CGFloat {
        let lines = notesText.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + max(1, Int(ceil(Double($1.count) / 44))) }
        return min(max(CGFloat(lines) * 17 + 8, 42), 148)
    }

    // MARK: Answer, question, delete

    @ViewBuilder
    private func answerRow(_ details: EventDetails) -> some View {
        if details.needsAnswer, invitation != nil {
            if let answer {
                Text(InvitationFormatting().answerText(answer))
                    .fontWeight(.semibold)
            } else {
                HStack(spacing: 8) {
                    Button("Accept") { answerInvitation(.accept) }
                        .buttonStyle(.borderedProminent)
                    Button("Maybe") { answerInvitation(.maybe) }
                    Button("Decline") { answerInvitation(.decline) }
                }
            }
        }
    }

    private func spanQuestion(_ spans: [RecurrenceSpan]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(spans == [.futureEvents]
                 ? "This is a repeating event. The change applies to this and all future events."
                 : "This is a repeating event. Save the change for:")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Cancel", action: revert)
                Spacer(minLength: 0)
                ForEach(Array(spans.enumerated()), id: \.offset) { index, span in
                    let button = Button(span == .thisEvent ? "This Event Only" : "All Future Events") { write(span) }
                    if index == 0 {
                        button.buttonStyle(.borderedProminent)
                    } else {
                        button
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Repeating event")
    }

    @ViewBuilder
    private func deleteRow(_ details: EventDetails) -> some View {
        if confirmsDelete {
            VStack(alignment: .leading, spacing: 8) {
                Text(details.isRecurring ? "Delete this repeating event?" : "Delete this event?")
                HStack(spacing: 8) {
                    Button("Cancel") { confirmsDelete = false }
                    Spacer(minLength: 0)
                    if details.isRecurring {
                        Button("This Event Only", role: .destructive) { delete(.thisEvent) }
                        Button("All Future Events", role: .destructive) { delete(.futureEvents) }
                    } else {
                        Button("Delete", role: .destructive) { delete(.thisEvent) }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Delete event")
        } else {
            Button("Delete Event", role: .destructive) { confirmsDelete = true }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
        }
    }

    // MARK: Loading

    private func load(_ event: CalendarEvent) {
        current = event
        guard let found = store.details(for: event) else {
            details = nil
            isGone = true
            return
        }
        isGone = false
        details = found
        saved = found.fields
        draft = found.fields
        syncTexts(force: true)
    }

    /// The parent's copy of the event changed (a save, or a change made elsewhere). Changes
    /// waiting for the repeating-event question stay on screen.
    private func adopt(_ event: CalendarEvent) {
        guard event != current else { return }
        if let draft, let saved, draft != saved {
            current = event
            if let found = store.details(for: event) {
                details = found
                self.saved = found.fields
            }
            return
        }
        current = event
        guard let found = store.details(for: event) else { return }
        details = found
        saved = found.fields
        draft = found.fields
        syncTexts(force: false)
    }

    /// Puts the fields' values into the text fields, except into the one being typed in.
    private func syncTexts(force: Bool) {
        guard let draft else { return }
        if force || focus != .title { titleText = draft.title }
        if force || focus != .location { locationText = draft.location }
        if force || focus != .url { urlText = draft.url }
        if force || focus != .notes { notesText = draft.notes }
    }

    private func findInvitation() async {
        invitation = nil
        guard let details, details.needsAnswer, let uid = details.externalID else { return }
        invitation = await model.unansweredInvitation(uid: uid)
    }

    // MARK: Changing

    private var pendingSpans: [RecurrenceSpan]? {
        guard let draft, let saved, let details else { return nil }
        if case .ask(let spans) = SaveRule(changes: draft.changes(from: saved), isRecurring: details.isRecurring) {
            return spans
        }
        return nil
    }

    /// Takes typed text into the fields and saves what changed.
    private func commitTexts() {
        guard var next = draft, details?.isReadOnly == false else { return }
        next.title = titleText
        next.location = locationText
        next.url = urlText
        next.notes = notesText
        guard next != draft else { return }
        draft = next
        commit()
    }

    private func setTiming(_ timing: EventTiming) {
        guard draft?.timing != timing else { return }
        draft?.timing = timing
        commit()
    }

    private func setAlerts(_ alerts: [EventAlert]) {
        draft?.alerts = alerts
        commit()
    }

    private func setCalendar(_ id: String) {
        guard draft?.calendarID != id else { return }
        draft?.calendarID = id
        commit()
    }

    private func chooseRepeat(_ choice: RepeatChoice) {
        guard let draft else { return }
        if choice == .custom {
            guard customRepeat == nil else {
                customRepeat = nil
                return
            }
            let form = CustomRepeat(rule: draft.repeatRule, start: draft.start, calendar: calendar)
            customRepeat = form
            // The form shows what it will save. A rule it can't show in full (say, "the second
            // Tuesday") stays until the form is changed.
            if draft.repeatRule.map(CustomRepeat.fits) ?? true {
                self.draft?.repeatRule = form.rule(start: draft.start, calendar: calendar)
                commit()
            }
            return
        }
        customRepeat = nil
        self.draft?.repeatRule = choice.rule
        commit()
    }

    /// A custom-form value that applies the form's rule when set.
    private func customBinding<Value>(_ keyPath: WritableKeyPath<CustomRepeat, Value>) -> Binding<Value> {
        Binding(
            get: { customRepeat?[keyPath: keyPath] ?? CustomRepeat(rule: nil, start: .now, calendar: calendar)[keyPath: keyPath] },
            set: { value in
                guard var form = customRepeat, let start = draft?.start else { return }
                form[keyPath: keyPath] = value
                customRepeat = form
                draft?.repeatRule = form.rule(start: start, calendar: calendar)
                commit()
            }
        )
    }

    /// Saves right away, or leaves the change for the repeating-event question.
    private func commit() {
        guard let draft, let saved, let details else { return }
        let changes = draft.changes(from: saved)
        guard !changes.isEmpty else { return }
        errorText = nil
        if SaveRule(changes: changes, isRecurring: details.isRecurring) == .saveNow {
            write(.thisEvent)
        }
    }

    /// Writes the waiting changes. On failure the view goes back to what EventKit has and
    /// says why in place.
    private func write(_ span: RecurrenceSpan) {
        guard let current, let draft, let saved else { return }
        switch store.update(current, from: saved, to: draft, span: span) {
        case .success(let updated):
            errorText = nil
            self.current = updated
            if let found = store.details(for: updated) {
                details = found
                self.saved = found.fields
                self.draft = found.fields
                syncTexts(force: false)
            }
            onSaved(updated)
        case .failure(let failure):
            self.draft = saved
            syncTexts(force: true)
            errorText = failure.message
        }
    }

    /// Esc: drops changes waiting for the question, or closes the delete confirmation.
    private func revert() {
        draft = saved
        syncTexts(force: true)
        customRepeat = nil
        confirmsDelete = false
        errorText = nil
    }

    private func delete(_ span: RecurrenceSpan) {
        guard let current else { return }
        if let failure = store.deleteFromEventView(current, span: span) {
            confirmsDelete = false
            errorText = failure.message
        } else {
            onClose()
        }
    }

    private func answerInvitation(_ value: InvitationReply.Answer) {
        guard let found = invitation, let service = model.invitations else { return }
        answer = value
        errorText = nil
        let calendarID = service.status(of: found.invitation).calendarID ?? saved?.calendarID
        if let failure = model.applyInvitationAnswerToCalendar(value, invitation: found.invitation, calendarID: calendarID) {
            errorText = failure
        }
        Task {
            do {
                try await service.answer(value, to: found.invitation, in: found.message)
            } catch {
                answer = nil
                errorText = "Couldn’t send your answer. \(error.localizedDescription)"
            }
        }
    }
}

private extension View {
    /// A menu that reads as its value: no bezel, a small chevron.
    func quietMenu() -> some View {
        menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.visible)
            .foregroundStyle(.primary)
            .fixedSize()
    }
}
