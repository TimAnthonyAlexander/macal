import AppKit
import MacalKit
import SwiftUI

/// Month view: week rows of the unbounded week strip that scroll vertically, six in view, with
/// as many event titles per day as fit, then "+N more". `position` is the top row's strip
/// week, fractional while scrolling; days outside the month filling most of the view are
/// dimmed. Animatable, so an animated change of the position redraws the rows on every frame.
struct MonthGridView: View, Animatable {
    var position: Double
    let strip: CalendarStrip
    let snapshot: CalendarSnapshot
    let actions: CalendarActions
    let selection: CalendarSelection?
    /// The selected event's view is showing.
    @Binding var isOpen: Bool
    /// A scroll wheel event, whether the pointer is over the grid, and the row height.
    let onScroll: (NSEvent, Bool, CGFloat) -> Bool

    var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    private let rows = CalendarMode.month.visibleCount
    private let lineHeight: CGFloat = 18
    private let dayHeaderHeight: CGFloat = 26

    private var layout: MonthLayout { snapshot.month }

    /// The grid's coordinate space, so a drag on a line knows which cell the pointer is over.
    private static let space = "MonthGrid"

    /// An event line being dragged to another day; resets on its own when the gesture ends.
    @GestureState private var gestureDrag: LineDrag?
    /// The start of the drag Esc canceled; that drag is ignored until it ends.
    @State private var canceledDragStart: CGPoint?
    /// ⌥ is held during the drag: dropping copies the event.
    @State private var isCopying = false
    @State private var dragKeys = EventDragKeys()

    private struct LineDrag {
        let event: CalendarEvent
        /// The day of the line that was grabbed.
        let day: Date
        let startLocation: CGPoint
        /// The day under the pointer.
        var target: Date
    }

    private var drag: LineDrag? {
        guard let gestureDrag, gestureDrag.startLocation != canceledDragStart else { return nil }
        return gestureDrag
    }

    private var calendar: Calendar { strip.calendar }

    var body: some View {
        let weeks = StripScroll.visible(position, count: rows)
        let focus = strip.focusMonth(topWeek: position, visibleWeeks: rows)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { weekday in
                    Text(snapshot.date(weekday, strip: strip), format: .dateTime.weekday(.abbreviated))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 8)
                }
            }
            .frame(height: 28)
            Divider()
            GeometryReader { proxy in
                let size = CGSize(width: proxy.size.width / 7, height: max(1, proxy.size.height / CGFloat(rows)))
                ZStack(alignment: .topLeading) {
                    ForEach(weeks, id: \.self) { week in
                        HStack(spacing: 0) {
                            ForEach(0..<7, id: \.self) { weekday in
                                cell(for: snapshot.date(week * 7 + weekday, strip: strip), size: size, focus: focus)
                                    .frame(width: size.width, height: size.height)
                            }
                        }
                        .offset(y: CGFloat(Double(week) - position) * size.height)
                    }
                    gridLines(weeks: weeks, cell: size)
                }
                // The position animates through this view's body; the rows must not animate again.
                .transaction { $0.animation = nil }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                // Rows scrolled partly out of view take no clicks outside it.
                .clipped()
                .contentShape(Rectangle())
                .coordinateSpace(.named(Self.space))
                .pointerStyle(drag != nil && isCopying ? .dragCopy : nil)
                .openedEventPopover(
                    isOpen ? selection?.event : nil,
                    at: openedRect(weeks: weeks, cell: size) ?? .zero,
                    arrowEdge: .trailing, isOpen: $isOpen, actions: actions
                )
                .background(ScrollWheelReader { event, isInside in onScroll(event, isInside, size.height) })
            }
        }
    }

    /// Where the selected event's line is drawn, for the popover's anchor.
    private func openedRect(weeks: Range<Int>, cell: CGSize) -> CGRect? {
        guard isOpen, let selection else { return nil }
        let index = strip.dayIndex(of: selection.day)
        let week = strip.weekIndex(of: selection.day)
        guard weeks.contains(week) else { return nil }
        let events = layout.eventsByDay[selection.day] ?? []
        guard let line = events.prefix(shownCount(events.count, height: cell.height))
            .firstIndex(where: { pieceID($0, on: selection.day) == selection.pieceID }) else { return nil }
        return CGRect(
            x: CGFloat(index - week * 7) * cell.width + 4,
            y: CGFloat(Double(week) - position) * cell.height + dayHeaderHeight + CGFloat(line) * lineHeight,
            width: cell.width - 8,
            height: lineHeight
        )
    }

    /// How many event lines fit in a cell; the last line becomes "+N more" when they don't.
    private func shownCount(_ count: Int, height: CGFloat) -> Int {
        let capacity = max(0, Int((height - dayHeaderHeight - 4) / lineHeight))
        return count > capacity ? max(0, capacity - 1) : count
    }

    private func pieceID(_ event: CalendarEvent, on day: Date) -> String {
        MonthLayout.pieceID(eventID: event.id, on: day)
    }

    /// Selects on a single click and opens on a double click, without waiting to tell them apart.
    private func click(_ piece: CalendarSelection) {
        if Click.isDouble {
            actions.open(piece)
        } else {
            actions.select(piece)
        }
    }

    /// A line above every row but the one at the top edge, and between the columns.
    private func gridLines(weeks: Range<Int>, cell: CGSize) -> some View {
        Canvas { context, size in
            var path = Path()
            for week in weeks {
                let y = (CGFloat(Double(week) - position) * cell.height).rounded()
                guard y > 0.5 else { continue }
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            for column in 1..<7 {
                let x = (CGFloat(column) * cell.width).rounded()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            context.stroke(path, with: .style(.separator), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }

    private func cell(for day: Date, size: CGSize, focus: Date) -> some View {
        let events = layout.eventsByDay[day] ?? []
        let shown = shownCount(events.count, height: size.height)
        let overflow = shown < events.count
        let inMonth = calendar.isDate(day, equalTo: focus, toGranularity: .month)
        let isDropTarget = dropTarget == day

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer(minLength: 0)
                dayNumber(day)
            }
            .frame(height: dayHeaderHeight)

            ForEach(events.prefix(shown)) { event in
                MonthEventLine(event: event, isSelected: selection?.event.id == event.id || drag?.event.id == event.id)
                    .frame(height: lineHeight)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        click(CalendarSelection(pieceID: pieceID(event, on: day), event: event, day: day))
                    }
                    .gesture(lineDragGesture(event, day: day, cellSize: size))
            }

            if overflow {
                Button("+\(events.count - shown) more") { actions.showDay(day) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: lineHeight)
                    .padding(.leading, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .opacity(inMonth ? 1 : 0.45)
        .background {
            if isDropTarget {
                Rectangle().fill(.fill.tertiary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if Click.isDouble {
                actions.create(day, day, true)
            } else {
                actions.selectSlot(CalendarSlot(day: day, time: nil))
            }
        }
    }

    // MARK: Dragging

    /// The day a drag would drop on; nil when nothing is dragged, or a read-only event is
    /// dragged without ⌥.
    private var dropTarget: Date? {
        guard let drag, isCopying || !drag.event.isReadOnly else { return nil }
        return drag.target
    }

    /// Moves (or with ⌥ copies) an event to the day under the pointer: timed events keep
    /// their time of day and duration, all-day events their number of days. Esc cancels.
    private func lineDragGesture(_ event: CalendarEvent, day: Date, cellSize: CGSize) -> some Gesture {
        // The grid's coordinate space is the visible rows, scrolled by `position`; the drag
        // can only start once scrolling has stopped, so the rows hold still under it.
        let position = position
        func dayUnder(_ point: CGPoint) -> Date {
            let week = StripScroll.unit(
                at: Double(point.y), position: position, unitLength: Double(cellSize.height), count: rows
            )
            let weekday = EventMove.column(atX: Double(point.x), columnWidth: Double(cellSize.width), count: 7)
            return snapshot.date(week * 7 + weekday, strip: strip)
        }
        return DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
            .updating($gestureDrag) { value, state, _ in
                if state == nil {
                    state = LineDrag(event: event, day: day, startLocation: value.startLocation, target: dayUnder(value.location))
                } else {
                    state?.target = dayUnder(value.location)
                }
            }
            .onChanged { value in
                guard value.startLocation != canceledDragStart, !dragKeys.isWatching else { return }
                // Dragging another event drops the selection; dragging the selected one keeps it.
                if let selection, selection.event.id != event.id { actions.deselect() }
                isCopying = EventDragKeys.isOptionDown
                let start = value.startLocation
                dragKeys.start(onEscape: { canceledDragStart = start }, onOption: { isCopying = $0 })
            }
            .onEnded { value in
                dragKeys.stop()
                defer { isCopying = false }
                guard value.startLocation != canceledDragStart else {
                    canceledDragStart = nil
                    return
                }
                guard isCopying || !event.isReadOnly else { return }
                let timing = EventMove.timing(
                    event.timing, grabbed: .day(day), droppedAt: .day(dayUnder(value.location)), calendar: calendar
                )
                guard !EventMove.isUnchanged(timing, from: event.timing, calendar: calendar) else { return }
                actions.drop(event, timing, isCopying)
            }
    }

    private func dayNumber(_ day: Date) -> some View {
        let isToday = calendar.isDateInToday(day)
        let isFirstOfMonth = calendar.component(.day, from: day) == 1
        let label = isFirstOfMonth
            ? day.formatted(.dateTime.month(.abbreviated).day())
            : day.formatted(.dateTime.day())
        return Button {
            actions.showDay(day)
        } label: {
            Text(label)
                .font(.callout)
                .fontWeight(isToday ? .semibold : .regular)
                .monospacedDigit()
                .foregroundStyle(isToday ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background {
                    if isToday {
                        Capsule().fill(Color.accentColor)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 2)
    }
}

/// One event in a month cell. All-day events are tinted bars; timed events show their start time.
/// Selection is a neutral gray behind the line.
struct MonthEventLine: View {
    let event: CalendarEvent
    let isSelected: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            CalendarColorBar(color: event.color, height: 11)
            Text(event.displayTitle)
                .lineLimit(1)
            Spacer(minLength: 2)
            if !event.belongsInAllDayRow {
                Text(event.start, format: .dateTime.hour().minute())
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.primary)
        .padding(.horizontal, 3)
        .frame(maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
            ZStack {
                if event.belongsInAllDayRow {
                    shape.fill(event.color.opacity(colorScheme == .dark ? 0.32 : 0.18))
                }
                if isSelected {
                    shape.fill(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.1))
                }
            }
        }
    }
}
