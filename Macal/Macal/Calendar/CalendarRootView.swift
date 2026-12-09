import SwiftUI

/// The calendar content pane: range title, day/week/month grids, toolbar and keyboard commands.
/// Construct with the app's shared `CalendarStore`: `CalendarRootView(store: store)`.
struct CalendarRootView: View {
    let store: CalendarStore
    @Environment(AppModel.self) private var model

    @State private var range: CalendarRange
    @State private var snapshot = CalendarSnapshot()
    @State private var selection: String?
    @State private var draft: EventDraft?
    @State private var pending: PendingChange?

    private static let modeKey = "calendar.viewMode"

    init(store: CalendarStore, initialMode: CalendarMode? = nil, initialDate: Date = .now) {
        self.store = store
        let stored = UserDefaults.standard.string(forKey: Self.modeKey).flatMap(CalendarMode.init(rawValue:))
        _range = State(initialValue: CalendarRange(
            mode: initialMode ?? stored ?? .week,
            anchor: initialDate,
            calendar: .autoupdatingCurrent
        ))
    }

    private enum PendingChange: Identifiable {
        case move(CalendarEvent, start: Date, end: Date)
        case delete(CalendarEvent)

        var id: String {
            switch self {
            case .move(let event, _, _): "move-\(event.id)"
            case .delete(let event): "delete-\(event.id)"
            }
        }
    }

    private struct ReloadKey: Equatable {
        let range: CalendarRange
        let revision: Int
    }

    var body: some View {
        Group {
            if store.access == .granted {
                content
            } else {
                CalendarAccessView(store: store)
            }
        }
        .task(id: ReloadKey(range: range, revision: store.revision)) {
            snapshot = CalendarSnapshot(range: range, events: store.events(in: range.interval))
        }
        .onChange(of: range) { selection = nil }
        .sheet(item: $draft) { draft in
            EventEditorView(store: store, draft: draft) { self.draft = nil }
        }
        .confirmationDialog(
            pendingTitle,
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible,
            presenting: pending
        ) { change in
            pendingButtons(change)
        }
        .alert(
            store.error?.title ?? "",
            isPresented: Binding(
                get: { store.error != nil && draft == nil },
                set: { if !$0 { store.error = nil } }
            ),
            presenting: store.error
        ) { _ in
            Button("OK") {}
        } message: { error in
            Text(error.message)
        }
    }

    // MARK: Content

    private var content: some View {
        // Draw from the snapshot's range so days and layout always match while a reload is pending.
        let shown = snapshot.range ?? range
        return VStack(spacing: 0) {
            // Title and controls share one header row inside the panel, level with the window
            // buttons (like the mail list title). As window-toolbar items they were centered on
            // a band the panel's top edge runs through, so they always touched that edge.
            HStack(alignment: .center, spacing: 12) {
                Text(range.title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 12)
                if store.access == .granted { headerControls }
            }
            .padding(.horizontal, 16)
            // Measured from the window's top edge (the panel itself starts 7 pt below it):
            // 19 pt leaves the controls 12 pt clear of the panel's top edge.
            .padding(.top, model.isSidebarVisible ? 19 : 10)
            .padding(.bottom, 10)

            switch shown.mode {
            case .day, .week:
                TimeGridView(
                    days: shown.days,
                    layout: snapshot.range == nil ? TimeGridLayout() : snapshot.timeGrid,
                    calendar: shown.calendar,
                    actions: actions,
                    selection: $selection
                )
                // The hour grid scrolls; never let it draw up behind the header.
                .clipped()
            case .month:
                MonthGridView(
                    range: shown,
                    layout: snapshot.range == nil ? MonthLayout() : snapshot.month,
                    actions: actions,
                    selection: $selection
                )
            }
        }
        .background { keyboardShortcuts }
        .ignoresSafeArea(.container, edges: model.isSidebarVisible ? .top : [])
    }

    private var actions: CalendarActions {
        CalendarActions(
            showDay: { day in range = CalendarRange(mode: .day, anchor: day, calendar: range.calendar) },
            create: { start, end, isAllDay in
                draft = EventDraft(start: start, end: end, isAllDay: isAllDay, calendarID: store.defaultCalendarID)
            },
            edit: { event in draft = EventDraft(event: event) },
            delete: { event in pending = .delete(event) },
            move: { event, start, end in
                if event.isRecurring {
                    pending = .move(event, start: start, end: end)
                } else {
                    store.move(event, start: start, end: end)
                }
            }
        )
    }

    // MARK: Toolbar and shortcuts

    /// View picker, previous/today/next and new event, in the Liquid Glass style the window
    /// toolbar would give them.
    private var headerControls: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Picker("View", selection: modeBinding) {
                    ForEach(CalendarMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                HStack(spacing: 0) {
                    Button("Previous", systemImage: "chevron.left") { step(-1) }
                        .labelStyle(.iconOnly)
                        .keyboardShortcut(.leftArrow, modifiers: .command)
                        .help("Previous")
                    Button("Today") { goToToday() }
                        .keyboardShortcut("t", modifiers: .command)
                        .help("Go to Today")
                    Button("Next", systemImage: "chevron.right") { step(1) }
                        .labelStyle(.iconOnly)
                        .keyboardShortcut(.rightArrow, modifiers: .command)
                        .help("Next")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)

                Button("New Event", systemImage: "plus") { newEvent() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .keyboardShortcut("n", modifiers: .command)
                    .help("New Event")
            }
        }
        .controlSize(.large)
    }

    /// ⌥⌘1/⌥⌘2/⌥⌘3 for day, week and month. The segmented picker can't carry shortcuts itself.
    private var keyboardShortcuts: some View {
        ZStack {
            // ⌘1–⌘5 belong to the sidebar items, so the views use ⌥⌘1/2/3.
            Button("Day") { setMode(.day) }.keyboardShortcut("1", modifiers: [.option, .command])
            Button("Week") { setMode(.week) }.keyboardShortcut("2", modifiers: [.option, .command])
            Button("Month") { setMode(.month) }.keyboardShortcut("3", modifiers: [.option, .command])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var modeBinding: Binding<CalendarMode> {
        Binding(get: { range.mode }, set: setMode)
    }

    private func setMode(_ mode: CalendarMode) {
        guard mode != range.mode else { return }
        range = CalendarRange(mode: mode, anchor: range.anchor, calendar: range.calendar)
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
    }

    private func step(_ direction: Int) {
        range = range.stepped(by: direction)
    }

    private func goToToday() {
        range = CalendarRange(mode: range.mode, anchor: .now, calendar: range.calendar)
    }

    /// A one-hour event at the next full hour if today is visible, else at 9:00 on the first visible day.
    private func newEvent() {
        let calendar = range.calendar
        let now = Date.now
        let start: Date
        if range.interval.contains(now) {
            start = calendar.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
        } else {
            let day = range.mode == .month
                ? (calendar.dateInterval(of: .month, for: range.anchor)?.start ?? range.interval.start)
                : range.interval.start
            start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        }
        let end = calendar.date(byAdding: .hour, value: 1, to: start) ?? start
        draft = EventDraft(start: start, end: end, calendarID: store.defaultCalendarID)
    }

    // MARK: Confirmations

    private var pendingTitle: String {
        switch pending {
        case .delete(let event):
            event.isRecurring ? "“\(event.displayTitle)” is a repeating event." : "Delete “\(event.displayTitle)”?"
        case .move(let event, _, _):
            "“\(event.displayTitle)” is a repeating event."
        case nil:
            ""
        }
    }

    @ViewBuilder
    private func pendingButtons(_ change: PendingChange) -> some View {
        switch change {
        case .delete(let event):
            if event.isRecurring {
                Button("Delete This Event Only", role: .destructive) { store.delete(event, span: .thisEvent) }
                Button("Delete All Future Events", role: .destructive) { store.delete(event, span: .futureEvents) }
            } else {
                Button("Delete Event", role: .destructive) { store.delete(event) }
            }
        case .move(let event, let start, let end):
            Button("Change Only This Event") { store.move(event, start: start, end: end, span: .thisEvent) }
            Button("Change All Future Events") { store.move(event, start: start, end: end, span: .futureEvents) }
        }
        Button("Cancel", role: .cancel) {}
    }
}
