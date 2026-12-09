import AppKit
import MacalKit
import SwiftUI

/// Day and week view on the unbounded day strip: `position` is the leftmost column's strip
/// day, fractional while the days scroll sideways. Animatable, so an animated change of the
/// position redraws the days in view on every frame.
struct TimeGridStrip: View, Animatable {
    var position: Double
    /// Day columns in view: 7 (week) or 1 (day).
    let count: Int
    let strip: CalendarStrip
    let snapshot: CalendarSnapshot
    let actions: CalendarActions
    let selection: CalendarSelection?
    @Binding var isOpen: Bool
    let reveal: TimeReveal?
    /// A scroll wheel event, whether the pointer is over the grid, and the column width.
    let onScroll: (NSEvent, Bool, CGFloat) -> Bool

    var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    var body: some View {
        let shown = StripScroll.visible(position, count: count)
        let grid = snapshot.timeGrid(shown, strip: strip)
        TimeGridView(
            days: grid.days, layout: grid.layout, shift: position - Double(shown.lowerBound), visibleCount: count,
            calendar: strip.calendar, actions: actions, selection: selection, isOpen: $isOpen,
            reveal: reveal, onScroll: onScroll
        )
        // The position animates through this view's body; the columns must not animate again.
        .transaction { $0.animation = nil }
    }
}

/// Minutes of the day the hour grid scrolls into view when `id` changes (a just-created event).
struct TimeReveal: Equatable {
    let id: Int
    let startMinute: Double
    let endMinute: Double
}

/// Day and week view: day headers, an all-day row, and a scrolling 24-hour grid. `days` are
/// the days at least partly in view; they slide left by `shift` columns while scrolling, under
/// a fixed hour gutter.
struct TimeGridView: View {
    let days: [Date]
    let layout: TimeGridLayout
    /// How far the first day's column is scrolled out of view to the left, in columns (0..<1).
    let shift: Double
    let visibleCount: Int
    let calendar: Calendar
    let actions: CalendarActions
    let selection: CalendarSelection?
    /// The selected event's view is showing.
    @Binding var isOpen: Bool
    let reveal: TimeReveal?
    let onScroll: (NSEvent, Bool, CGFloat) -> Bool

    private static let hourHeight: CGFloat = 48
    private var hourHeight: CGFloat { Self.hourHeight }
    private let gutterWidth: CGFloat = 56
    private let laneHeight: CGFloat = 22
    private let snapMinutes: Double = 15

    /// The scroll content's coordinate space, shared by the all-day row and the hour grid so a
    /// drag can cross from one to the other.
    private static let space = "TimeGridContent"

    /// The drag in progress; resets on its own when the gesture ends or is canceled.
    @GestureState private var gestureDrag: DragState?
    /// The start of the drag Esc canceled; that drag is ignored until it ends.
    @State private var canceledDragStart: CGPoint?
    /// ⌥ is held during the drag: dropping copies the event.
    @State private var isCopying = false
    @State private var dragKeys = EventDragKeys()
    @State private var geometry = ContentGeometry()
    @State private var contentWidth: CGFloat = 0
    @State private var position: ScrollPosition

    private struct DragState {
        enum Kind { case move, resize }
        enum Source {
            case piece(TimedSegment)
            case bar(AllDayBar)

            var event: CalendarEvent {
                switch self {
                case .piece(let segment): segment.event
                case .bar(let bar): bar.event
                }
            }
        }

        let source: Source
        let kind: Kind
        /// Both in the scroll content's coordinate space.
        let startLocation: CGPoint
        var location: CGPoint

        var event: CalendarEvent { source.event }
    }

    /// Where the pinned header ends and the hour grid starts in the scroll content, and how
    /// far it is scrolled. Kept in a plain object so scrolling doesn't redraw the grid; drags
    /// and reveals read it when they need it.
    private final class ContentGeometry {
        var headerBottom: CGFloat = 0
        var gridTop: CGFloat = 0
        var scroll = ScrollMetrics()
    }

    private struct ScrollMetrics: Equatable {
        var offset: CGFloat = 0
        var height: CGFloat = 0
        var contentHeight: CGFloat = 0
    }

    private var drag: DragState? {
        guard let gestureDrag, gestureDrag.startLocation != canceledDragStart else { return nil }
        return gestureDrag
    }

    init(
        days: [Date], layout: TimeGridLayout, shift: Double, visibleCount: Int, calendar: Calendar,
        actions: CalendarActions, selection: CalendarSelection?, isOpen: Binding<Bool>,
        reveal: TimeReveal?, onScroll: @escaping (NSEvent, Bool, CGFloat) -> Bool
    ) {
        self.days = days
        self.layout = layout
        self.shift = shift
        self.visibleCount = visibleCount
        self.calendar = calendar
        self.actions = actions
        self.selection = selection
        _isOpen = isOpen
        self.reveal = reveal
        self.onScroll = onScroll
        // Start an hour before now when today is visible, else at 8:00. The pinned header sits
        // above the grid inside the scroll content, so a content offset of y lands hour y/height
        // right below it.
        let now = Date.now
        let hour = days.contains { calendar.isDate($0, inSameDayAs: now) }
            ? max(0, calendar.component(.hour, from: now) - 1)
            : 8
        initialOffset = CGFloat(min(hour, 16)) * Self.hourHeight
        _position = State(initialValue: ScrollPosition(y: initialOffset))
    }

    private let initialOffset: CGFloat
    @State private var didApplyInitialOffset = false

    var body: some View {
        let columnWidth = max(1, (contentWidth - gutterWidth) / CGFloat(max(visibleCount, 1)))
        let preview = dragPreview(columnWidth: columnWidth)
        // Header and all-day row are pinned inside the same scroll content as the grid, so all
        // three share one width whether or not the system shows a legacy scroller.
        ScrollView(.vertical) {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    grid(columnWidth: columnWidth, preview: preview)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .named(Self.space)).minY
                        } action: { [geometry] in geometry.gridTop = $0 }
                } header: {
                    VStack(spacing: 0) {
                        header(columnWidth: columnWidth)
                        allDayRow(columnWidth: columnWidth, preview: preview)
                        Divider()
                    }
                    .background(.background)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.frame(in: .named(Self.space)).maxY
                    } action: { [geometry] in geometry.headerBottom = $0 }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .coordinateSpace(.named(Self.space))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: ScrollMetrics.self) { scroll in
            ScrollMetrics(offset: scroll.contentOffset.y, height: scroll.containerSize.height, contentHeight: scroll.contentSize.height)
        } action: { [geometry] _, metrics in
            geometry.scroll = metrics
        }
        .pointerStyle(drag?.kind == .move && isCopying ? .dragCopy : nil)
        .background(ScrollWheelReader { event, isInside in onScroll(event, isInside, columnWidth) })
        .onAppear {
            // The initial ScrollPosition is not applied before the first layout, so set it once here.
            guard !didApplyInitialOffset else { return }
            didApplyInitialOffset = true
            position.scrollTo(y: initialOffset)
        }
        .onChange(of: reveal) { _, reveal in
            if let reveal { scrollToShow(reveal) }
        }
    }

    /// Scrolls the hours so a just-created event shows below the pinned header.
    private func scrollToShow(_ reveal: TimeReveal) {
        let scroll = geometry.scroll
        guard let offset = ScrollReveal.offset(
            showing: reveal.startMinute / 60 * Double(hourHeight),
            to: reveal.endMinute / 60 * Double(hourHeight),
            from: Double(scroll.offset),
            visibleHeight: Double(scroll.height - geometry.gridTop),
            margin: Double(hourHeight) / 2,
            maxOffset: Double(scroll.contentHeight - scroll.height)
        ) else { return }
        position.scrollTo(y: CGFloat(offset))
    }

    // MARK: Scrolled columns

    /// How far the days are scrolled to the left, in points.
    private func xShift(_ columnWidth: CGFloat) -> CGFloat {
        CGFloat(shift) * columnWidth
    }

    /// `content`, the shown days side by side with the first at x = 0, moved left by the scroll
    /// offset and clipped to the visible columns, which also bound its clicks.
    private func columns<Content: View>(
        columnWidth: CGFloat, height: CGFloat, @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .frame(width: columnWidth * CGFloat(days.count), height: height, alignment: .topLeading)
            .offset(x: -xShift(columnWidth))
            .frame(width: columnWidth * CGFloat(visibleCount), height: height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
    }

    // MARK: Header

    private func header(columnWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: gutterWidth)
            columns(columnWidth: columnWidth, height: 36) {
                HStack(spacing: 0) {
                    ForEach(days, id: \.self) { day in
                        dayHeader(day, columnWidth: columnWidth)
                    }
                }
            }
        }
        .font(.callout)
        .frame(height: 36)
    }

    private func dayHeader(_ day: Date, columnWidth: CGFloat) -> some View {
        let isToday = calendar.isDateInToday(day)
        return Button {
            actions.showDay(day)
        } label: {
            HStack(spacing: 5) {
                Text(day, format: .dateTime.weekday(visibleCount == 1 ? .wide : .abbreviated))
                    .foregroundStyle(.secondary)
                Text(day, format: .dateTime.day())
                    .fontWeight(isToday ? .semibold : .regular)
                    .foregroundStyle(isToday ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background {
                        if isToday {
                            Capsule().fill(Color.accentColor)
                        }
                    }
            }
            .frame(width: columnWidth, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(visibleCount > 1)
    }

    // MARK: All-day row

    private func allDayRow(columnWidth: CGFloat, preview: DragPreview?) -> some View {
        let lanes = max(layout.laneCount, 1)
        let height = CGFloat(lanes) * laneHeight + 4
        return HStack(alignment: .top, spacing: 0) {
            Text("all-day")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: gutterWidth - 8, alignment: .trailing)
                .padding(.trailing, 8)
                .padding(.top, 6)
            let opened = isOpen ? layout.allDayBars.first(where: { $0.id == selection?.pieceID }) : nil
            columns(columnWidth: columnWidth, height: height) {
                allDayBars(columnWidth: columnWidth, preview: preview)
            }
            // The selection's copy of the event: it follows saves before the layout reloads.
            .openedEventPopover(
                opened == nil ? nil : selection?.event,
                at: opened.map { barFrame($0, columnWidth: columnWidth).offsetBy(dx: -xShift(columnWidth), dy: 0) } ?? .zero,
                arrowEdge: .bottom, isOpen: $isOpen, actions: actions
            )
        }
        .frame(height: height)
        .background(alignment: .leading) {
            HStack(spacing: 0) {
                Color.clear.frame(width: gutterWidth)
                columns(columnWidth: columnWidth, height: height) { dayDividers(columnWidth: columnWidth) }
            }
            .allowsHitTesting(false)
        }
    }

    /// The all-day bars of the shown days, the first day's column at x = 0.
    private func allDayBars(columnWidth: CGFloat, preview: DragPreview?) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { location in
                    let day = days[dayIndex(atX: location.x, columnWidth: columnWidth)]
                    if Click.isDouble {
                        actions.create(day, day, true)
                    } else {
                        actions.selectSlot(CalendarSlot(day: day, time: nil))
                    }
                }
            ForEach(layout.allDayBars) { bar in
                let frame = barFrame(bar, columnWidth: columnWidth)
                EventBlockView(
                    event: bar.event, isSelected: selection?.event.id == bar.event.id,
                    height: frame.height, showsTime: false
                )
                .frame(width: frame.width, height: frame.height)
                .opacity(isLeaving(bar.event, preview: preview) ? 0.3 : 1)
                .contentShape(Rectangle())
                .onTapGesture {
                    click(CalendarSelection(pieceID: bar.id, event: bar.event, day: days[bar.firstDay]))
                }
                .gesture(dragGesture(.bar(bar), kind: .move, columnWidth: columnWidth))
                .position(x: frame.midX, y: frame.midY)
            }
            // Where the dragged event lands, over the row's first lane (or its own lane
            // when it is already a bar here).
            if let preview {
                ForEach(preview.layout.allDayBars) { bar in
                    let frame = barFrame(bar, lane: preview.lane, columnWidth: columnWidth)
                    EventBlockView(event: bar.event, isSelected: true, height: frame.height, showsTime: false)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func barFrame(_ bar: AllDayBar, lane: Int? = nil, columnWidth: CGFloat) -> CGRect {
        CGRect(
            x: CGFloat(bar.firstDay) * columnWidth + 2,
            y: CGFloat(lane ?? bar.lane) * laneHeight + 2,
            width: CGFloat(bar.lastDay - bar.firstDay + 1) * columnWidth - 4,
            height: laneHeight - 3
        )
    }

    /// Selects on a single click and opens on a double click, without waiting to tell them apart.
    private func click(_ piece: CalendarSelection) {
        if Click.isDouble {
            actions.open(piece)
        } else {
            actions.select(piece)
        }
    }

    // MARK: Hour grid

    private func grid(columnWidth: CGFloat, preview: DragPreview?) -> some View {
        let totalHeight = hourHeight * 24
        let opened = isOpen ? layout.segments.first(where: { $0.id == selection?.pieceID }) : nil
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ForEach(0..<24, id: \.self) { hour in
                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(.separator)
                            .frame(height: hour == 0 ? 0 : 0.5)
                            .padding(.leading, gutterWidth)
                        Spacer(minLength: 0)
                    }
                    .frame(height: hourHeight)
                }
            }

            HStack(spacing: 0) {
                Color.clear.frame(width: gutterWidth)
                columns(columnWidth: columnWidth, height: totalHeight) {
                    ZStack(alignment: .topLeading) {
                        dayDividers(columnWidth: columnWidth)
                            .allowsHitTesting(false)

                        Color.clear
                            .contentShape(Rectangle())
                            .frame(width: columnWidth * CGFloat(days.count), height: totalHeight)
                            .onTapGesture { location in
                                emptyClick(at: location, columnWidth: columnWidth)
                            }

                        ForEach(layout.segments) { segment in
                            eventBlock(segment, columnWidth: columnWidth, preview: preview)
                        }

                        // Where the dragged event lands: every piece of it, across days.
                        if let preview {
                            ForEach(preview.layout.segments) { segment in
                                let frame = blockFrame(for: segment, columnWidth: columnWidth)
                                EventBlockView(event: segment.event, isSelected: true, height: frame.height)
                                    .frame(width: frame.width, height: frame.height)
                                    .position(x: frame.midX, y: frame.midY)
                                    .allowsHitTesting(false)
                            }
                        }

                        TimelineView(.everyMinute) { context in
                            nowLine(now: context.date, columnWidth: columnWidth)
                        }
                        .frame(width: columnWidth * CGFloat(days.count), height: totalHeight, alignment: .topLeading)
                        .allowsHitTesting(false)
                    }
                }
                .openedEventPopover(
                    opened == nil ? nil : selection?.event,
                    at: opened.map { blockFrame(for: $0, columnWidth: columnWidth).offsetBy(dx: -xShift(columnWidth), dy: 0) } ?? .zero,
                    arrowEdge: .trailing, isOpen: $isOpen, actions: actions
                )
            }

            TimelineView(.everyMinute) { context in
                hourLabels(now: context.date)
            }
            .allowsHitTesting(false)
        }
        .frame(width: gutterWidth + columnWidth * CGFloat(visibleCount), height: totalHeight, alignment: .topLeading)
    }

    /// A hairline at the left edge of every shown day's column.
    private func dayDividers(columnWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(days.indices, id: \.self) { _ in
                HStack(spacing: 0) {
                    Rectangle().fill(.separator).frame(width: 0.5)
                    Spacer(minLength: 0)
                }
                .frame(width: columnWidth)
            }
        }
    }

    /// Hour labels in the fixed gutter, redrawn every minute. The label nearest the current
    /// time gives way to the current time while today is shown.
    private func hourLabels(now: Date) -> some View {
        let showsToday = days.contains { calendar.isDate($0, inSameDayAs: now) }
        let nowY = nowOffset(now)
        return ZStack(alignment: .topLeading) {
            ForEach(1..<24, id: \.self) { hour in
                let y = CGFloat(hour) * hourHeight
                if !showsToday || abs(y - nowY) > 10 {
                    Text(hourLabel(hour))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: gutterWidth - 8, alignment: .trailing)
                        .position(x: (gutterWidth - 8) / 2, y: y)
                }
            }
            if showsToday {
                Text(now, format: .dateTime.hour().minute())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: gutterWidth - 8, alignment: .trailing)
                    .position(x: (gutterWidth - 8) / 2, y: nowY)
            }
        }
        .frame(width: gutterWidth, height: hourHeight * 24, alignment: .topLeading)
    }

    /// The current-time line across today's column, in the scrolled columns.
    @ViewBuilder
    private func nowLine(now: Date, columnWidth: CGFloat) -> some View {
        if let todayIndex = days.firstIndex(where: { calendar.isDate($0, inSameDayAs: now) }) {
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: columnWidth, height: 1.5)
                .position(x: (CGFloat(todayIndex) + 0.5) * columnWidth, y: nowOffset(now))
        }
    }

    private func nowOffset(_ now: Date) -> CGFloat {
        let minutes = Double(calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now))
        return CGFloat(minutes / 60) * hourHeight
    }

    private func hourLabel(_ hour: Int) -> String {
        let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: days.first ?? .now) ?? .now
        return date.formatted(.dateTime.hour())
    }

    // MARK: Events

    @ViewBuilder
    private func eventBlock(_ segment: TimedSegment, columnWidth: CGFloat, preview: DragPreview?) -> some View {
        let frame = blockFrame(for: segment, columnWidth: columnWidth)
        let resizable = segment.isWholeEvent && !segment.event.isReadOnly
        let isDragged = drag?.event.id == segment.event.id
        EventBlockView(
            event: segment.event, isSelected: selection?.event.id == segment.event.id || isDragged,
            height: frame.height
        )
            .frame(width: frame.width, height: frame.height)
            .opacity(isLeaving(segment.event, preview: preview) ? 0.3 : 1)
            .overlay(alignment: .bottom) {
                if resizable {
                    Color.clear
                        .frame(height: 6)
                        .contentShape(Rectangle())
                        .pointerStyle(.frameResize(position: .bottom))
                        .gesture(dragGesture(.piece(segment), kind: .resize, columnWidth: columnWidth))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                click(CalendarSelection(pieceID: segment.id, event: segment.event, day: days[segment.dayIndex]))
            }
            .gesture(dragGesture(.piece(segment), kind: .move, columnWidth: columnWidth))
            .position(x: frame.midX, y: frame.midY)
    }

    private func blockFrame(for segment: TimedSegment, columnWidth: CGFloat) -> CGRect {
        let visibleEnd = max(segment.endMinute, segment.startMinute + TimeGridLayout.minimumVisibleMinutes)
        let slotWidth = (columnWidth - 6) / CGFloat(segment.columnCount)
        let x = CGFloat(segment.dayIndex) * columnWidth + 2 + CGFloat(segment.column) * slotWidth
        let y = CGFloat(segment.startMinute / 60) * hourHeight + 1
        let height = CGFloat((visibleEnd - segment.startMinute) / 60) * hourHeight - 2
        return CGRect(x: x, y: y, width: max(slotWidth - 2, 4), height: max(height, 12))
    }

    // MARK: Dragging

    /// The dragged event drawn where it would land.
    private struct DragPreview {
        let eventID: String
        /// The moved event alone, laid out over the shown days.
        let layout: TimeGridLayout
        /// The all-day lane to draw a bar in: the dragged bar's own, else the first.
        let lane: Int
        let isCopy: Bool
    }

    private func dragPreview(columnWidth: CGFloat) -> DragPreview? {
        guard let drag, let timing = proposal(for: drag, columnWidth: columnWidth) else { return nil }
        var lane = 0
        if case .bar(let bar) = drag.source { lane = bar.lane }
        return DragPreview(
            eventID: drag.event.id,
            layout: TimeGridLayout(events: [drag.event.moved(to: timing)], days: days, calendar: calendar),
            lane: lane,
            isCopy: drag.kind == .move && isCopying
        )
    }

    /// A moved event stays faint where it was until the drop; a copied one stays as it is.
    private func isLeaving(_ event: CalendarEvent, preview: DragPreview?) -> Bool {
        guard let preview else { return false }
        return !preview.isCopy && preview.eventID == event.id
    }

    /// The shown day under `x` in the scroll content's coordinate space, where the columns
    /// start after the gutter and are scrolled left by the strip's shift.
    private func column(atX x: CGFloat, columnWidth: CGFloat) -> Int {
        EventMove.column(
            atX: Double(x - gutterWidth + xShift(columnWidth)), columnWidth: Double(columnWidth), count: days.count
        )
    }

    private func pieceStart(_ segment: TimedSegment) -> Date {
        days[segment.dayIndex].addingTimeInterval(segment.startMinute * 60)
    }

    /// The timing the drag would give the event; nil when it would not change it, or when the
    /// event is read-only and ⌥ isn't held.
    private func proposal(for drag: DragState, columnWidth: CGFloat) -> EventTiming? {
        let event = drag.event
        let isCopy = drag.kind == .move && isCopying
        guard isCopy || !event.isReadOnly else { return nil }
        let timing: EventTiming
        switch (drag.kind, drag.source) {
        case (.resize, .piece(let segment)):
            let delta = Double((drag.location.y - drag.startLocation.y) / hourHeight) * 60
            let end = min(1440, max(
                segment.startMinute + snapMinutes,
                EventMove.snapped(segment.endMinute + delta, step: snapMinutes)
            ))
            timing = EventTiming(start: event.start, end: days[segment.dayIndex].addingTimeInterval(end * 60), isAllDay: false)
        case (.resize, .bar):
            return nil
        case (.move, .piece(let segment)):
            timing = EventMove.timing(
                event.timing, grabbed: .piece(start: pieceStart(segment)),
                droppedAt: place(for: drag, columnWidth: columnWidth), calendar: calendar
            )
        case (.move, .bar):
            let grabbed = days[column(atX: drag.startLocation.x, columnWidth: columnWidth)]
            timing = EventMove.timing(
                event.timing, grabbed: .day(grabbed),
                droppedAt: place(for: drag, columnWidth: columnWidth), calendar: calendar
            )
        }
        return EventMove.isUnchanged(timing, from: event.timing, calendar: calendar) ? nil : timing
    }

    /// Where the pointer is: the all-day row while it is over the pinned header, else the hour
    /// grid. A dragged timed piece's top edge moves with the pointer in 15-minute steps; a bar
    /// dragged into the grid starts at the pointer's time.
    private func place(for drag: DragState, columnWidth: CGFloat) -> EventMove.Place {
        let day = days[column(atX: drag.location.x, columnWidth: columnWidth)]
        if drag.location.y < geometry.headerBottom { return .allDayRow(day) }
        switch drag.source {
        case .piece(let segment):
            let minute = EventMove.pieceStartMinute(
                from: segment.startMinute,
                movedBy: Double((drag.location.y - drag.startLocation.y) / hourHeight) * 60,
                length: segment.endMinute - segment.startMinute,
                isWholeEvent: segment.isWholeEvent,
                step: snapMinutes
            )
            return .time(day.addingTimeInterval(minute * 60))
        case .bar:
            let pointerMinute = Double((drag.location.y - geometry.gridTop) / hourHeight) * 60
            let minute = EventMove.dropStartMinute(
                atMinute: pointerMinute, length: EventMove.defaultDuration / 60, step: snapMinutes
            )
            return .time(day.addingTimeInterval(minute * 60))
        }
    }

    /// Moves (or with ⌥ copies) a piece or bar, or resizes a timed event from its bottom edge.
    /// The grid shows where it lands while dragging; Esc cancels.
    private func dragGesture(_ source: DragState.Source, kind: DragState.Kind, columnWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
            .updating($gestureDrag) { value, state, _ in
                if state == nil {
                    state = DragState(source: source, kind: kind, startLocation: value.startLocation, location: value.location)
                } else {
                    state?.location = value.location
                }
            }
            .onChanged { value in
                guard value.startLocation != canceledDragStart, !dragKeys.isWatching else { return }
                // Dragging another event drops the selection; dragging the selected one keeps it.
                if let selection, selection.event.id != source.event.id { actions.deselect() }
                isCopying = kind == .move && EventDragKeys.isOptionDown
                let start = value.startLocation
                dragKeys.start(
                    onEscape: { canceledDragStart = start },
                    onOption: { isCopying = kind == .move && $0 }
                )
            }
            .onEnded { value in
                dragKeys.stop()
                defer { isCopying = false }
                guard value.startLocation != canceledDragStart else {
                    canceledDragStart = nil
                    return
                }
                let final = DragState(source: source, kind: kind, startLocation: value.startLocation, location: value.location)
                guard let timing = proposal(for: final, columnWidth: columnWidth) else { return }
                actions.drop(final.event, timing, kind == .move && isCopying)
            }
    }

    /// A single click remembers the slot (for Paste) and deselects; a double click creates a
    /// one-hour event there.
    private func emptyClick(at location: CGPoint, columnWidth: CGFloat) {
        let day = days[dayIndex(atX: location.x, columnWidth: columnWidth)]
        let minutes = (Double(location.y / hourHeight) * 60 / snapMinutes).rounded(.down) * snapMinutes
        let clamped = min(max(0, minutes), 1440 - 60)
        guard Click.isDouble else {
            actions.selectSlot(CalendarSlot(day: day, time: clamped * 60))
            return
        }
        guard let start = calendar.date(byAdding: .minute, value: Int(clamped), to: day),
              let end = calendar.date(byAdding: .hour, value: 1, to: start) else { return }
        actions.create(start, end, false)
    }

    private func dayIndex(atX x: CGFloat, columnWidth: CGFloat) -> Int {
        min(max(0, Int(x / columnWidth)), days.count - 1)
    }
}
