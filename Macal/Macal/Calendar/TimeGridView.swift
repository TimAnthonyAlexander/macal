import SwiftUI

/// Day and week view: day headers, an all-day row, and a scrolling 24-hour grid.
struct TimeGridView: View {
    let days: [Date]
    let layout: TimeGridLayout
    let calendar: Calendar
    let actions: CalendarActions
    @Binding var selection: String?

    private static let hourHeight: CGFloat = 48
    private var hourHeight: CGFloat { Self.hourHeight }
    private let gutterWidth: CGFloat = 56
    private let laneHeight: CGFloat = 22
    private let snapMinutes: Double = 15

    @State private var drag: DragState?
    @State private var contentWidth: CGFloat = 0
    @State private var position: ScrollPosition

    private struct DragState {
        enum Kind { case move, resize }
        let segmentID: String
        let kind: Kind
        var translation: CGSize
    }

    init(
        days: [Date], layout: TimeGridLayout, calendar: Calendar,
        actions: CalendarActions, selection: Binding<String?>
    ) {
        self.days = days
        self.layout = layout
        self.calendar = calendar
        self.actions = actions
        _selection = selection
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
        let columnWidth = max(1, (contentWidth - gutterWidth) / CGFloat(max(days.count, 1)))
        // Header and all-day row are pinned inside the same scroll content as the grid, so all
        // three share one width whether or not the system shows a legacy scroller.
        ScrollView(.vertical) {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    grid(columnWidth: columnWidth)
                } header: {
                    VStack(spacing: 0) {
                        header(columnWidth: columnWidth)
                        allDayRow(columnWidth: columnWidth)
                        Divider()
                    }
                    .background(.background)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        .scrollPosition($position)
        .onAppear {
            // The initial ScrollPosition is not applied before the first layout, so set it once here.
            guard !didApplyInitialOffset else { return }
            didApplyInitialOffset = true
            position.scrollTo(y: initialOffset)
        }
    }

    // MARK: Header

    private func header(columnWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: gutterWidth)
            ForEach(days, id: \.self) { day in
                let isToday = calendar.isDateInToday(day)
                Button {
                    actions.showDay(day)
                } label: {
                    HStack(spacing: 5) {
                        Text(day, format: .dateTime.weekday(days.count == 1 ? .wide : .abbreviated))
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
                .allowsHitTesting(days.count > 1)
            }
        }
        .font(.callout)
        .frame(height: 36)
    }

    // MARK: All-day row

    private func allDayRow(columnWidth: CGFloat) -> some View {
        let lanes = max(layout.laneCount, 1)
        let height = CGFloat(lanes) * laneHeight + 4
        return HStack(alignment: .top, spacing: 0) {
            Text("all-day")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: gutterWidth - 8, alignment: .trailing)
                .padding(.trailing, 8)
                .padding(.top, 6)
            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { location in
                        let index = dayIndex(atX: location.x, columnWidth: columnWidth)
                        actions.create(days[index], days[index], true)
                    }
                ForEach(layout.allDayBars) { bar in
                    let width = CGFloat(bar.lastDay - bar.firstDay + 1) * columnWidth - 4
                    EventBlockView(event: bar.event, isSelected: selection == bar.id, showsTime: false)
                        .frame(width: width, height: laneHeight - 3)
                        .contentShape(Rectangle())
                        .onTapGesture { selection = bar.id }
                        .popover(isPresented: popoverBinding(bar.id), arrowEdge: .bottom) {
                            detail(for: bar.event)
                        }
                        .position(
                            x: CGFloat(bar.firstDay) * columnWidth + 2 + width / 2,
                            y: CGFloat(bar.lane) * laneHeight + 2 + (laneHeight - 3) / 2
                        )
                }
            }
            .frame(width: columnWidth * CGFloat(days.count), height: height)
        }
        .frame(height: height)
        .background(alignment: .leading) { dayDividers(columnWidth: columnWidth) }
    }

    // MARK: Hour grid

    private func grid(columnWidth: CGFloat) -> some View {
        let totalHeight = hourHeight * 24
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
            dayDividers(columnWidth: columnWidth)

            Color.clear
                .contentShape(Rectangle())
                .frame(width: columnWidth * CGFloat(days.count), height: totalHeight)
                .onTapGesture(count: 2) { location in
                    createEvent(at: location, columnWidth: columnWidth)
                }
                .offset(x: gutterWidth)

            ForEach(layout.segments) { segment in
                eventBlock(segment, columnWidth: columnWidth)
            }

            TimelineView(.everyMinute) { context in
                timeOverlay(now: context.date, columnWidth: columnWidth)
            }
            .allowsHitTesting(false)
        }
        .frame(width: gutterWidth + columnWidth * CGFloat(days.count), height: totalHeight, alignment: .topLeading)
    }

    private func dayDividers(columnWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: gutterWidth)
            ForEach(days.indices, id: \.self) { _ in
                HStack(spacing: 0) {
                    Rectangle().fill(.separator).frame(width: 0.5)
                    Spacer(minLength: 0)
                }
                .frame(width: columnWidth)
            }
        }
        .allowsHitTesting(false)
    }

    /// Hour labels and the current-time line, redrawn every minute. The label nearest the
    /// current time is hidden so the two never overlap.
    private func timeOverlay(now: Date, columnWidth: CGFloat) -> some View {
        let todayIndex = days.firstIndex { calendar.isDate($0, inSameDayAs: now) }
        let nowMinutes = Double(calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now))
        let nowY = CGFloat(nowMinutes / 60) * hourHeight
        return ZStack(alignment: .topLeading) {
            ForEach(1..<24, id: \.self) { hour in
                let y = CGFloat(hour) * hourHeight
                if todayIndex == nil || abs(y - nowY) > 10 {
                    Text(hourLabel(hour))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: gutterWidth - 8, alignment: .trailing)
                        .position(x: (gutterWidth - 8) / 2, y: y)
                }
            }
            if let todayIndex {
                Text(now, format: .dateTime.hour().minute())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: gutterWidth - 8, alignment: .trailing)
                    .position(x: (gutterWidth - 8) / 2, y: nowY)
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: columnWidth, height: 1.5)
                    .position(x: gutterWidth + (CGFloat(todayIndex) + 0.5) * columnWidth, y: nowY)
            }
        }
        .frame(width: gutterWidth + columnWidth * CGFloat(days.count), height: hourHeight * 24, alignment: .topLeading)
    }

    private func hourLabel(_ hour: Int) -> String {
        let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: days.first ?? .now) ?? .now
        return date.formatted(.dateTime.hour())
    }

    // MARK: Events

    @ViewBuilder
    private func eventBlock(_ segment: TimedSegment, columnWidth: CGFloat) -> some View {
        let frame = blockFrame(for: segment, columnWidth: columnWidth)
        let draggable = segment.isWholeEvent && segment.event.isEditable
        let isDragging = drag?.segmentID == segment.id
        EventBlockView(event: segment.event, isSelected: selection == segment.id || isDragging)
            .frame(width: frame.width, height: frame.height)
            .overlay(alignment: .bottom) {
                if draggable {
                    Color.clear
                        .frame(height: 6)
                        .contentShape(Rectangle())
                        .pointerStyle(.frameResize(position: .bottom))
                        .gesture(dragGesture(segment, kind: .resize, columnWidth: columnWidth))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selection = segment.id }
            .gesture(dragGesture(segment, kind: .move, columnWidth: columnWidth), including: draggable ? .all : .subviews)
            .popover(isPresented: popoverBinding(segment.id), arrowEdge: .trailing) {
                detail(for: segment.event)
            }
            .position(x: frame.midX, y: frame.midY)
            .zIndex(isDragging ? 1 : 0)
    }

    private func blockFrame(for segment: TimedSegment, columnWidth: CGFloat) -> CGRect {
        var dayIndex = segment.dayIndex
        var startMinute = segment.startMinute
        var endMinute = segment.endMinute
        if let drag, drag.segmentID == segment.id {
            let proposal = proposedMinutes(for: segment, drag: drag, columnWidth: columnWidth)
            dayIndex = proposal.dayIndex
            startMinute = proposal.start
            endMinute = proposal.end
        }
        let visibleEnd = max(endMinute, startMinute + TimeGridLayout.minimumVisibleMinutes)
        let slotWidth = (columnWidth - 6) / CGFloat(segment.columnCount)
        let x = gutterWidth + CGFloat(dayIndex) * columnWidth + 2 + CGFloat(segment.column) * slotWidth
        let y = CGFloat(startMinute / 60) * hourHeight + 1
        let height = CGFloat((visibleEnd - startMinute) / 60) * hourHeight - 2
        return CGRect(x: x, y: y, width: max(slotWidth - 2, 4), height: max(height, 12))
    }

    private func proposedMinutes(
        for segment: TimedSegment, drag: DragState, columnWidth: CGFloat
    ) -> (dayIndex: Int, start: Double, end: Double) {
        let deltaMinutes = Double(drag.translation.height / hourHeight) * 60
        switch drag.kind {
        case .move:
            let duration = segment.endMinute - segment.startMinute
            let rawStart = segment.startMinute + deltaMinutes
            let start = min(max(0, snapped(rawStart)), 1440 - max(duration, snapMinutes))
            let deltaDays = days.count > 1 ? Int((drag.translation.width / columnWidth).rounded()) : 0
            let day = min(max(0, segment.dayIndex + deltaDays), days.count - 1)
            return (day, start, start + duration)
        case .resize:
            let end = min(1440, max(segment.startMinute + snapMinutes, snapped(segment.endMinute + deltaMinutes)))
            return (segment.dayIndex, segment.startMinute, end)
        }
    }

    private func snapped(_ minutes: Double) -> Double {
        (minutes / snapMinutes).rounded() * snapMinutes
    }

    private func dragGesture(_ segment: TimedSegment, kind: DragState.Kind, columnWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                selection = nil
                drag = DragState(segmentID: segment.id, kind: kind, translation: value.translation)
            }
            .onEnded { value in
                let final = DragState(segmentID: segment.id, kind: kind, translation: value.translation)
                let proposal = proposedMinutes(for: segment, drag: final, columnWidth: columnWidth)
                drag = nil
                guard proposal.dayIndex != segment.dayIndex
                    || proposal.start != segment.startMinute
                    || proposal.end != segment.endMinute else { return }
                let day = days[proposal.dayIndex]
                guard let start = calendar.date(byAdding: .second, value: Int(proposal.start * 60), to: day),
                      let end = calendar.date(byAdding: .second, value: Int(proposal.end * 60), to: day) else { return }
                actions.move(segment.event, start, end)
            }
    }

    private func createEvent(at location: CGPoint, columnWidth: CGFloat) {
        let index = dayIndex(atX: location.x, columnWidth: columnWidth)
        let minutes = (Double(location.y / hourHeight) * 60 / snapMinutes).rounded(.down) * snapMinutes
        let clamped = min(max(0, minutes), 1440 - 60)
        guard let start = calendar.date(byAdding: .minute, value: Int(clamped), to: days[index]),
              let end = calendar.date(byAdding: .hour, value: 1, to: start) else { return }
        actions.create(start, end, false)
    }

    private func dayIndex(atX x: CGFloat, columnWidth: CGFloat) -> Int {
        min(max(0, Int(x / columnWidth)), days.count - 1)
    }

    private func popoverBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { selection == id },
            set: { if !$0, selection == id { selection = nil } }
        )
    }

    private func detail(for event: CalendarEvent) -> some View {
        EventDetailView(
            event: event,
            onEdit: { selection = nil; actions.edit(event) },
            onDelete: { selection = nil; actions.delete(event) }
        )
    }
}
