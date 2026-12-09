import SwiftUI

/// Sheet for creating or editing an event. Saves through the store and stays open on failure.
struct EventEditorView: View {
    let store: CalendarStore
    let onClose: () -> Void

    @State private var draft: EventDraft
    @State private var askForSpan = false
    @State private var failure: CalendarStore.StoreError?
    @FocusState private var titleFocused: Bool

    init(store: CalendarStore, draft: EventDraft, onClose: @escaping () -> Void) {
        self.store = store
        self.onClose = onClose
        _draft = State(initialValue: draft)
    }

    var body: some View {
        Form {
            Section {
                TextField("Title", text: $draft.title, prompt: Text("New Event"))
                    .focused($titleFocused)
            }
            Section {
                Toggle("All-day", isOn: $draft.isAllDay)
                DatePicker("Starts", selection: startBinding, displayedComponents: dateComponents)
                DatePicker("Ends", selection: $draft.end, in: draft.start..., displayedComponents: dateComponents)
            }
            Section {
                Picker("Calendar", selection: $draft.calendarID) {
                    ForEach(writableGroups) { group in
                        Section(group.title) {
                            ForEach(group.calendars) { calendar in
                                Text(calendar.title).tag(Optional(calendar.id))
                            }
                        }
                    }
                }
            }
            Section {
                TextField("Location", text: $draft.location)
                TextField("Notes", text: $draft.notes, axis: .vertical)
                    .lineLimit(3...8)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle(draft.isNew ? "New Event" : "Edit Event")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: onClose)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(draft.isNew ? "Add" : "Save", action: save)
                    .disabled(draft.calendarID == nil)
            }
        }
        .onAppear { titleFocused = true }
        .onChange(of: draft.isAllDay) { _, isAllDay in
            if !isAllDay { giveTimedDefaults() }
        }
        .confirmationDialog(
            "This is a repeating event.",
            isPresented: $askForSpan,
            titleVisibility: .visible
        ) {
            Button("Save for This Event Only") { commit(.thisEvent) }
            Button("Save for Future Events") { commit(.futureEvents) }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            failure?.title ?? "",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
            presenting: failure
        ) { _ in
            Button("OK") {}
        } message: { failure in
            Text(failure.message)
        }
    }

    /// Moving the start keeps the event's duration.
    private var startBinding: Binding<Date> {
        Binding(
            get: { draft.start },
            set: { newStart in
                let duration = max(0, draft.end.timeIntervalSince(draft.start))
                draft.start = newStart
                draft.end = newStart.addingTimeInterval(duration)
            }
        )
    }

    private var dateComponents: DatePickerComponents {
        draft.isAllDay ? [.date] : [.date, .hourAndMinute]
    }

    private var writableGroups: [CalendarSourceGroup] {
        store.sourceGroups.compactMap { group in
            let calendars = group.calendars.filter(\.allowsModifications)
            guard !calendars.isEmpty else { return nil }
            return CalendarSourceGroup(id: group.id, title: group.title, typeName: group.typeName, calendars: calendars)
        }
    }

    /// Turning all-day off on a midnight-to-midnight range gives a one-hour slot at 9:00.
    private func giveTimedDefaults() {
        let calendar = Calendar.autoupdatingCurrent
        guard calendar.startOfDay(for: draft.start) == draft.start else { return }
        let start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: draft.start) ?? draft.start
        draft.start = start
        draft.end = calendar.date(byAdding: .hour, value: 1, to: start) ?? start
    }

    private func save() {
        if draft.original?.isRecurring == true {
            askForSpan = true
        } else {
            commit(.thisEvent)
        }
    }

    private func commit(_ span: RecurrenceSpan) {
        if store.save(draft, span: span) {
            onClose()
        } else {
            failure = store.error
            store.error = nil
        }
    }
}
