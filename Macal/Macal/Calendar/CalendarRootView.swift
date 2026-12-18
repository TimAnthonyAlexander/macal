import AppKit
import MacalKit
import SwiftUI
import UniformTypeIdentifiers

/// The calendar content pane: title, day/week/month grids, toolbar and keyboard commands.
/// Construct with the app's shared `CalendarStore`: `CalendarRootView(store: store)`.
///
/// The grids scroll along an unbounded `CalendarStrip`: day and week views sideways by days,
/// the month view vertically by weeks. `position` is the strip day of the leftmost column or
/// the strip week of the top row; events load for a window of days around it.
struct CalendarRootView: View {
    let store: CalendarStore
    @Environment(AppModel.self) private var model

    @State private var mode: CalendarMode
    @State private var position: Double
    /// The date last navigated to, kept while it stays in view so switching views lands on it.
    @State private var anchor: Date
    @State private var strip: CalendarStrip
    /// The strip days whose events are loaded.
    @State private var loadedDays: Range<Int>
    @State private var scroller = StripScroller()
    /// Scrolls the hour grid to a just-created event.
    @State private var reveal: TimeReveal?
    @State private var snapshot = CalendarSnapshot()
    @State private var selection: CalendarSelection?
    /// The selected event is open (its event view shows).
    @State private var isOpen = false
    /// Counts openings, so each opening of the event view starts fresh.
    @State private var openID = 0
    /// The open event view selects its title (a just-created event).
    @State private var selectsTitle = false
    /// A text field in the event view has focus: ⌘←/⌘→/⌘T belong to it, not to navigation.
    @State private var isEditingText = false
    /// A just-created event to select and open once the grid has reloaded with it.
    @State private var pendingOpen: String?
    /// A dragged event whose view was showing, to open again at its new place after the reload.
    @State private var pendingReopen: String?
    /// The event whose view the current mouse press closed (the popover closes on any click
    /// outside it), so dragging that event can open it again where it lands.
    @State private var closedByMouseDown: String?
    /// The empty place last clicked, where Paste puts events.
    @State private var slot: CalendarSlot?
    @State private var pending: PendingChange?
    @FocusState private var isFocused: Bool

    private static let modeKey = "calendar.viewMode"

    init(store: CalendarStore, initialMode: CalendarMode? = nil, initialDate: Date = .now) {
        self.store = store
        let stored = UserDefaults.standard.string(forKey: Self.modeKey).flatMap(CalendarMode.init(rawValue:))
        let mode = initialMode ?? stored ?? .week
        let strip = CalendarStrip(calendar: .autoupdatingCurrent)
        let position = Self.position(showing: initialDate, in: mode, strip: strip)
        _mode = State(initialValue: mode)
        _strip = State(initialValue: strip)
        _anchor = State(initialValue: initialDate)
        _position = State(initialValue: position)
        _loadedDays = State(initialValue: Self.loadWindow(loaded: nil, mode: mode, position: position))
    }

    // MARK: Strip positions

    /// Where the view sits to show `date`: its day, the week holding it, or its month.
    private static func position(showing date: Date, in mode: CalendarMode, strip: CalendarStrip) -> Double {
        switch mode {
        case .day: Double(strip.dayIndex(of: date))
        case .week: Double(strip.weekIndex(of: date) * 7)
        case .month: Double(strip.monthTopWeek(for: date))
        }
    }

    /// The strip days at least partly in view.
    private static func visibleDays(mode: CalendarMode, position: Double) -> Range<Int> {
        let shown = StripScroll.visible(position, count: mode.visibleCount)
        return mode == .month ? (shown.lowerBound * 7)..<(shown.upperBound * 7) : shown
    }

    /// Loads a few weeks around the days in view, and again only when scrolling nears the
    /// window's edge.
    private static func loadWindow(loaded: Range<Int>?, mode: CalendarMode, position: Double) -> Range<Int> {
        let (padding, margin) = switch mode {
        case .day: (14, 4)
        case .week: (21, 7)
        case .month: (42, 14)
        }
        return CalendarLoadWindow.days(
            loaded: loaded, visible: visibleDays(mode: mode, position: position), padding: padding, margin: margin
        )
    }

    /// The farthest an animated jump travels, so it never passes through days that aren't
    /// loaded; longer jumps start this close to their target.
    private var animationReach: Double {
        switch mode {
        case .day: 3
        case .week: 14
        case .month: 6
        }
    }

    /// The whole days (or week rows) in view once scrolling settles.
    private var settledStart: Int { Int(position.rounded()) }

    /// The days in view once scrolling settles, as dates.
    private var shownInterval: DateInterval {
        let first = mode == .month ? settledStart * 7 : settledStart
        let count = mode == .month ? 7 * mode.visibleCount : mode.visibleCount
        return DateInterval(start: strip.day(first), end: strip.day(first + count))
    }

    /// The month filling most of the month view.
    private var focusMonth: Date {
        strip.focusMonth(topWeek: position, visibleWeeks: mode.visibleCount)
    }

    /// The anchor while it is still in view, else the leftmost day or the month in focus.
    private var currentAnchor: Date {
        switch mode {
        case .day, .week:
            shownInterval.contains(anchor) ? anchor : shownInterval.start
        case .month:
            strip.calendar.isDate(anchor, equalTo: focusMonth, toGranularity: .month) ? anchor : focusMonth
        }
    }

    private enum PendingChange: Identifiable {
        case move(CalendarEvent, to: EventTiming, reopen: Bool)
        case delete(CalendarEvent)

        var id: String {
            switch self {
            case .move(let event, _, _): "move-\(event.id)"
            case .delete(let event): "delete-\(event.id)"
            }
        }
    }

    private struct ReloadKey: Equatable {
        let mode: CalendarMode
        let days: Range<Int>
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
        .task(id: ReloadKey(mode: mode, days: loadedDays, revision: store.revision)) {
            let interval = DateInterval(start: strip.day(loadedDays.lowerBound), end: strip.day(loadedDays.upperBound))
            snapshot = CalendarSnapshot(mode: mode, days: loadedDays, strip: strip, events: store.events(in: interval))
            refreshSelection()
        }
        .onChange(of: Self.visibleDays(mode: mode, position: position)) {
            loadedDays = Self.loadWindow(loaded: loadedDays, mode: mode, position: position)
        }
        .onChange(of: isOpen) { wasOpen, nowOpen in
            let closedByPress = wasOpen && !nowOpen && NSEvent.pressedMouseButtons & 1 != 0
            closedByMouseDown = closedByPress ? selection?.event.id : nil
        }
        .onChange(of: model.palette.calendarRequest, initial: true) { handlePaletteRequest() }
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
                get: { store.error != nil },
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
        // Day and week share their layout; a month snapshot draws nothing in them (and the
        // other way round) until the reload replaces it.
        let shown = (snapshot.mode == .month) == (mode == .month) ? snapshot : CalendarSnapshot()
        return VStack(spacing: 0) {
            // Title and controls share one header row inside the panel, level with the window
            // buttons (like the mail list title). As window-toolbar items they were centered on
            // a band the panel's top edge runs through, so they always touched that edge.
            HStack(alignment: .center, spacing: 12) {
                Text(title)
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

            Group {
                switch mode {
                case .day, .week:
                    TimeGridStrip(
                        position: position,
                        count: mode.visibleCount,
                        strip: strip,
                        snapshot: shown,
                        actions: actions,
                        selection: selection,
                        isOpen: $isOpen,
                        reveal: reveal,
                        onScroll: scrollHandler(.horizontal)
                    )
                    // The hour grid scrolls; never let it draw up behind the header.
                    .clipped()
                case .month:
                    MonthGridView(
                        position: position,
                        strip: strip,
                        snapshot: shown,
                        actions: actions,
                        selection: selection,
                        isOpen: $isOpen,
                        onScroll: scrollHandler(.vertical)
                    )
                }
            }
            // The grids take keyboard focus. Cut, Copy, Paste and Delete are the Edit menu's own
            // items, so they act on events only while the grid has focus and never take ⌘C, ⌘V
            // or ⌫ from a text field.
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(.return) {
                guard let selection else { return .ignored }
                actions.open(selection)
                return .handled
            }
            .onKeyPress(.escape) {
                guard selection != nil || slot != nil else { return .ignored }
                clearSelection()
                return .handled
            }
            .onCopyCommand(perform: selection.map { selection in { copy(selection.event) } })
            .onCutCommand(perform: editableSelection.map { event in { cut(event) } })
            .onPasteCommand(of: [.plainText], validator: { _ in clipboardEvent() }, perform: paste)
            .onDeleteCommand(perform: editableSelection.map { event in { actions.delete(event) } })
            .focusedValue(\.calendarCommands, CalendarCommands(duplicate: editableSelection.map { event in
                { duplicate(event) }
            }))
            .onAppear { isFocused = true }
        }
        .background { keyboardShortcuts }
        .ignoresSafeArea(.container, edges: model.isSidebarVisible ? .top : [])
    }

    private var actions: CalendarActions {
        CalendarActions(
            showDay: { day in show(mode: .day, at: day) },
            select: { piece in
                selection = piece
                isOpen = false
                slot = nil
                closedByMouseDown = nil
                isFocused = true
            },
            open: { piece in open(piece, selectingTitle: false) },
            selectSlot: { place in
                selection = nil
                isOpen = false
                slot = place
                closedByMouseDown = nil
                isFocused = true
            },
            deselect: { clearSelection() },
            create: { start, end, isAllDay in
                createEvent(at: EventTiming(start: start, end: end, isAllDay: isAllDay))
            },
            delete: { event in pending = .delete(event) },
            drop: { event, timing, isCopy in
                let reopen = selection?.event.id == event.id && (isOpen || closedByMouseDown == event.id)
                closedByMouseDown = nil
                if isCopy {
                    // A copy is a new event, so it never asks about the series; a read-only
                    // event's copy goes to the default calendar.
                    store.createCopy(of: event, at: timing, inDefaultCalendar: event.isReadOnly)
                } else if event.isRecurring {
                    pending = .move(event, to: timing, reopen: reopen)
                } else {
                    move(event, to: timing, span: .thisEvent, reopen: reopen)
                }
            },
            saved: { event in
                // Keep the popover on its piece until the reload finds where the event is now.
                guard let current = selection else { return }
                selection = CalendarSelection(pieceID: current.pieceID, event: event, day: current.day)
            },
            editingText: { isEditingText = $0 },
            openID: openID,
            selectsTitle: selectsTitle
        )
    }

    // MARK: Selection and event commands

    private func open(_ piece: CalendarSelection, selectingTitle: Bool) {
        selection = piece
        slot = nil
        selectsTitle = selectingTitle
        openID += 1
        isOpen = true
        isFocused = true
    }

    /// Creates "New Event" right away, like Apple Calendar, and opens it with the title
    /// selected once the grid shows it. Closing without typing keeps "New Event".
    private func createEvent(at timing: EventTiming) {
        guard let event = store.createEvent(at: timing) else { return }
        clearSelection()
        scrollIntoView(timing)
        pendingOpen = event.id
    }

    /// Brings a just-created event into view before it opens: its day (the week holding it,
    /// or its month, when it is not shown) and, in the hour grid, its time.
    private func scrollIntoView(_ timing: EventTiming) {
        let visible = Self.visibleDays(mode: mode, position: position.rounded())
        if !visible.contains(strip.dayIndex(of: timing.start)) {
            scroller.cancelSnap()
            anchor = timing.start
            position = Self.position(showing: timing.start, in: mode, strip: strip)
        }
        guard mode != .month, !timing.isAllDay else { return }
        let dayStart = strip.calendar.startOfDay(for: timing.start)
        let start = timing.start.timeIntervalSince(dayStart) / 60
        let end = min(1440, max(start + 15, timing.end.timeIntervalSince(dayStart) / 60))
        reveal = TimeReveal(id: (reveal?.id ?? 0) + 1, startMinute: start, endMinute: end)
    }

    private func clearSelection() {
        selection = nil
        isOpen = false
        slot = nil
        closedByMouseDown = nil
    }

    /// Moves a dragged event. A selected event stays selected at its new place (its id changes
    /// with its start), and opens there again when its view was showing.
    private func move(_ event: CalendarEvent, to timing: EventTiming, span: RecurrenceSpan, reopen: Bool) {
        guard let saved = store.move(event, to: timing, span: span),
              let current = selection, current.event.id == event.id else { return }
        selection = CalendarSelection(pieceID: current.pieceID, event: saved, day: current.day)
        if reopen {
            isOpen = false
            pendingReopen = saved.id
        }
    }

    /// After a reload: opens a just-created event, or points the selection at the reloaded
    /// event (finding its piece again when a save moved it), or drops it when it is gone.
    private func refreshSelection() {
        let visible = Self.visibleDays(mode: mode, position: position.rounded())
        if let id = pendingOpen {
            pendingOpen = nil
            if let piece = snapshot.piece(forEventID: id, visible: visible) {
                open(piece, selectingTitle: true)
                return
            }
        }
        if let id = pendingReopen {
            pendingReopen = nil
            if let piece = snapshot.piece(forEventID: id, visible: visible) {
                open(piece, selectingTitle: false)
                return
            }
        }
        guard let current = selection else { return }
        guard let event = snapshot.eventsByID[current.event.id] else {
            clearSelection()
            return
        }
        if snapshot.contains(pieceID: current.pieceID, eventID: event.id) {
            if event != current.event {
                selection = CalendarSelection(pieceID: current.pieceID, event: event, day: current.day)
            }
        } else if let piece = snapshot.piece(forEventID: event.id, visible: visible) {
            selection = piece
        } else {
            clearSelection()
        }
    }

    private var editableSelection: CalendarEvent? {
        guard let event = selection?.event, event.isEditable else { return nil }
        return event
    }

    /// Remembers the event and returns its plain-text form for the system pasteboard.
    private func copy(_ event: CalendarEvent) -> [NSItemProvider] {
        let text = EventText.describe(
            title: event.displayTitle,
            timing: event.timing,
            location: event.location,
            calendarTitle: event.calendarTitle,
            calendar: strip.calendar
        )
        store.clipboard.store(event, text: text)
        return [NSItemProvider(object: text as NSString)]
    }

    /// Copies, then deletes through the usual flow (which asks about repeating events).
    private func cut(_ event: CalendarEvent) -> [NSItemProvider] {
        let providers = copy(event)
        actions.delete(event)
        return providers
    }

    /// The copied event while the pasteboard still holds its text; Paste is disabled otherwise.
    private func clipboardEvent() -> CalendarEvent? {
        store.clipboard.item(forPasteboardText: NSPasteboard.general.string(forType: .string))
    }

    /// Pastes on the clicked slot (at its time in the hour grid), else on the selected event's
    /// day, else today when shown, else the first shown day; timed events keep their time of day.
    private func paste(_ event: CalendarEvent) {
        let calendar = strip.calendar
        let day = EventPlacement.pasteDay(
            selectedDay: slot?.day ?? selection?.day,
            today: .now,
            visible: shownInterval,
            shownDay: firstShownDay,
            calendar: calendar
        )
        let timing = EventPlacement.paste(event.timing, onDay: day, at: slot?.time, calendar: calendar)
        store.createCopy(of: event, at: timing)
    }

    private func duplicate(_ event: CalendarEvent) {
        store.createCopy(of: event, at: EventPlacement.duplicate(event.timing, calendar: strip.calendar))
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
                        .keyboardShortcut(navigationShortcut(.leftArrow))
                        .help("Previous")
                    Button("Today") { goToToday() }
                        .keyboardShortcut(navigationShortcut("t"))
                        .help("Go to Today")
                    Button("Next", systemImage: "chevron.right") { step(1) }
                        .labelStyle(.iconOnly)
                        .keyboardShortcut(navigationShortcut(.rightArrow))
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

    private func navigationShortcut(_ key: KeyEquivalent) -> KeyboardShortcut? {
        isEditingText ? nil : KeyboardShortcut(key, modifiers: .command)
    }

    /// ⌥⌘1/⌥⌘2/⌥⌘3 for day, week and month. The segmented picker can't carry shortcuts itself.
    private var keyboardShortcuts: some View {
        ZStack {
            // ⌘1–⌘6 belong to the sidebar items, so the views use ⌥⌘1/2/3.
            Button("Day") { setMode(.day) }.keyboardShortcut("1", modifiers: [.option, .command])
            Button("Week") { setMode(.week) }.keyboardShortcut("2", modifiers: [.option, .command])
            Button("Month") { setMode(.month) }.keyboardShortcut("3", modifiers: [.option, .command])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var modeBinding: Binding<CalendarMode> {
        Binding(get: { mode }, set: setMode)
    }

    private func setMode(_ newMode: CalendarMode) {
        guard newMode != mode else { return }
        show(mode: newMode, at: currentAnchor)
        UserDefaults.standard.set(newMode.rawValue, forKey: Self.modeKey)
    }

    /// Switches to `newMode` showing `date`, without animation.
    private func show(mode newMode: CalendarMode, at date: Date) {
        scroller.cancelSnap()
        clearSelection()
        anchor = date
        mode = newMode
        position = Self.position(showing: date, in: newMode, strip: strip)
    }

    /// The day view's title is its day; the week view's the seven days in view (from the
    /// leftmost, which need not be the first weekday after swiping); the month view's the
    /// month filling most of it.
    private var title: String {
        switch mode {
        case .day:
            return strip.day(settledStart).formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        case .week:
            let first = strip.day(settledStart), last = strip.day(settledStart + 6)
            return (first..<last).formatted(.interval.month(.abbreviated).day().year())
        case .month:
            return focusMonth.formatted(.dateTime.month(.wide).year())
        }
    }

    /// Previous/Next: a day; a week, landing on the first weekday again after swiping; or the
    /// month before or after the one in focus.
    private func step(_ direction: Int) {
        switch mode {
        case .day:
            let target = settledStart + direction
            scroll(to: Double(target), anchor: strip.day(target))
        case .week:
            let target = StripScroll.alignedStep(from: settledStart, by: direction, period: 7)
            let moved = strip.calendar.date(byAdding: .day, value: target - settledStart, to: currentAnchor) ?? currentAnchor
            let days = target..<(target + 7)
            scroll(to: Double(target), anchor: days.contains(strip.dayIndex(of: moved)) ? moved : strip.day(target))
        case .month:
            let month = strip.calendar.date(byAdding: .month, value: direction, to: currentAnchor) ?? currentAnchor
            scroll(to: Double(strip.monthTopWeek(for: month)), anchor: month)
        }
    }

    private func goToToday() {
        go(to: .now)
    }

    /// Scrolls to the day, week or month holding `date`.
    private func go(to date: Date) {
        scroll(to: Self.position(showing: date, in: mode, strip: strip), anchor: date)
    }

    /// Scrolls to `target` with an animation; a long way only animates its last part.
    private func scroll(to target: Double, anchor date: Date) {
        scroller.cancelSnap()
        clearSelection()
        anchor = date
        let start = StripScroll.animationStart(from: position, to: target, maxDistance: animationReach)
        guard start != position else {
            withAnimation(.smooth(duration: 0.35)) { position = target }
            return
        }
        position = start
        // Let the jump draw before animating the rest, or the animation would start from the
        // old position.
        let jumpMode = mode
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(20))
            guard mode == jumpMode, position == start else { return }
            withAnimation(.smooth(duration: 0.35)) { position = target }
        }
    }

    /// Creates a one-hour event at the next full hour if today is visible, else at 9:00 on the
    /// first visible day, and opens it.
    private func newEvent() {
        let calendar = strip.calendar
        let now = Date.now
        let start: Date
        if shownInterval.contains(now) {
            start = calendar.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
        } else {
            let day = firstShownDay
            start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        }
        let end = calendar.date(byAdding: .hour, value: 1, to: start) ?? start
        createEvent(at: EventTiming(start: start, end: end, isAllDay: false))
    }

    /// The leftmost day in view, or the first day of the month in focus.
    private var firstShownDay: Date {
        mode == .month ? focusMonth : shownInterval.start
    }

    /// Switches the view, shows a day, or opens a new event, as the command palette asked.
    private func handlePaletteRequest() {
        guard let request = model.palette.calendarRequest else { return }
        model.palette.calendarRequest = nil
        switch request.kind {
        case .mode(let mode):
            setMode(mode)
        case .day(let day):
            go(to: day)
        case .dayView(let day):
            show(mode: .day, at: day)
        case .newEvent:
            if store.access == .granted { newEvent() }
        }
    }

    /// Scroll wheel events for the grid along `axis`; scrolling closes the open event view,
    /// whose anchor would slide away under it.
    private func scrollHandler(_ axis: StripScrollTracker.Axis) -> (NSEvent, Bool, CGFloat) -> Bool {
        { event, isInside, unitLength in
            scroller.handle(event, isInside: isInside, axis: axis, unitLength: unitLength, position: $position) {
                if isOpen { isOpen = false }
            }
        }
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
        case .move(let event, let timing, let reopen):
            Button("Move This Event Only") { move(event, to: timing, span: .thisEvent, reopen: reopen) }
            Button("Move All Future Events") { move(event, to: timing, span: .futureEvents, reopen: reopen) }
        }
        Button("Cancel", role: .cancel) {}
    }
}

/// The calendar's Edit menu items beyond Cut, Copy, Paste and Delete, published by the
/// focused calendar grid. Nil whenever the grid does not have focus.
struct CalendarCommands {
    /// Nil when no editable event is selected.
    var duplicate: (() -> Void)?
}

extension FocusedValues {
    @Entry var calendarCommands: CalendarCommands?
}

extension CalendarEvent {
    var timing: EventTiming { EventTiming(start: start, end: end, isAllDay: isAllDay) }
}
