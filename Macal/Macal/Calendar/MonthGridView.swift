import SwiftUI

/// Month view: a 6×7 grid with as many event titles per day as fit, then "+N more".
struct MonthGridView: View {
    let range: CalendarRange
    let layout: MonthLayout
    let actions: CalendarActions
    @Binding var selection: String?

    private let lineHeight: CGFloat = 18
    private let dayHeaderHeight: CGFloat = 26

    private var calendar: Calendar { range.calendar }

    var body: some View {
        let days = range.days
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(days.prefix(7), id: \.self) { day in
                    Text(day, format: .dateTime.weekday(.abbreviated))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 8)
                }
            }
            .frame(height: 28)
            Divider()
            GeometryReader { proxy in
                let cellHeight = proxy.size.height / 6
                let cellWidth = proxy.size.width / 7
                VStack(spacing: 0) {
                    ForEach(0..<6, id: \.self) { week in
                        HStack(spacing: 0) {
                            ForEach(0..<7, id: \.self) { weekday in
                                let index = week * 7 + weekday
                                if index < days.count {
                                    cell(for: days[index], height: cellHeight)
                                        .frame(width: cellWidth, height: cellHeight)
                                }
                            }
                        }
                    }
                }
                .overlay { gridLines(cellWidth: cellWidth, cellHeight: cellHeight) }
            }
        }
    }

    private func gridLines(cellWidth: CGFloat, cellHeight: CGFloat) -> some View {
        Canvas { context, size in
            var path = Path()
            for row in 1..<6 {
                let y = (CGFloat(row) * cellHeight).rounded()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            for column in 1..<7 {
                let x = (CGFloat(column) * cellWidth).rounded()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            context.stroke(path, with: .style(.separator), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }

    private func cell(for day: Date, height: CGFloat) -> some View {
        let events = layout.eventsByDay[day] ?? []
        let capacity = max(0, Int((height - dayHeaderHeight - 4) / lineHeight))
        let overflow = events.count > capacity
        let shown = overflow ? max(0, capacity - 1) : events.count
        let inMonth = range.isInDisplayedMonth(day)

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer(minLength: 0)
                dayNumber(day)
            }
            .frame(height: dayHeaderHeight)

            ForEach(events.prefix(shown)) { event in
                let selectionID = "\(event.id)@\(day.timeIntervalSinceReferenceDate)"
                MonthEventLine(event: event, isSelected: selection == selectionID)
                    .frame(height: lineHeight)
                    .contentShape(Rectangle())
                    .onTapGesture { selection = selectionID }
                    .popover(isPresented: popoverBinding(selectionID), arrowEdge: .trailing) {
                        EventDetailView(
                            event: event,
                            onEdit: { selection = nil; actions.edit(event) },
                            onDelete: { selection = nil; actions.delete(event) }
                        )
                    }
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
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { actions.create(day, day, true) }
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

    private func popoverBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { selection == id },
            set: { if !$0, selection == id { selection = nil } }
        )
    }
}

/// One event in a month cell. All-day events are tinted bars; timed events show their start time.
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
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                    .monospacedDigit()
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 3)
        .frame(maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(background)
        }
    }

    private var background: Color {
        if isSelected { return event.color }
        if event.belongsInAllDayRow { return event.color.opacity(colorScheme == .dark ? 0.32 : 0.18) }
        return .clear
    }
}
