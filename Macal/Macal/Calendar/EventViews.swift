import SwiftUI

/// Callbacks from the grids to `CalendarRootView`, which owns editing, deletion and navigation.
struct CalendarActions {
    var showDay: (Date) -> Void = { _ in }
    var create: (_ start: Date, _ end: Date, _ isAllDay: Bool) -> Void = { _, _, _ in }
    var edit: (CalendarEvent) -> Void = { _ in }
    var delete: (CalendarEvent) -> Void = { _ in }
    var move: (_ event: CalendarEvent, _ start: Date, _ end: Date) -> Void = { _, _, _ in }
}

/// The calendar color mark used everywhere an event or calendar is identified.
struct CalendarColorBar: View {
    let color: Color
    var height: CGFloat? = nil

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(color)
            .frame(width: 3, height: height)
    }
}

/// A timed or all-day event drawn as a tinted block with the calendar color as its left edge.
struct EventBlockView: View {
    let event: CalendarEvent
    let isSelected: Bool
    var showsTime = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 34
            HStack(alignment: .top, spacing: 0) {
                Rectangle()
                    .fill(event.color)
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    if compact || !showsTime {
                        singleLine
                    } else {
                        Text(event.displayTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(max(1, Int((proxy.size.height - 18) / 14)))
                        Text(timeText)
                            .font(.caption2)
                            .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, compact ? 1 : 3)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .background(event.color.opacity(isSelected ? 1 : (colorScheme == .dark ? 0.32 : 0.18)))
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }

    private var singleLine: some View {
        HStack(spacing: 4) {
            Text(event.displayTitle)
                .font(.caption.weight(.semibold))
                .layoutPriority(1)
            if showsTime && !event.belongsInAllDayRow {
                Text(event.start, format: .dateTime.hour().minute())
                    .font(.caption2)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
        }
        .lineLimit(1)
    }

    private var timeText: String {
        (event.start..<event.end).formatted(.interval.hour().minute())
    }
}

/// The popover shown when an event is clicked.
struct EventDetailView: View {
    let event: CalendarEvent
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(event.displayTitle)
                    .font(.title3.weight(.semibold))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(whenLines, id: \.self) { line in
                    Text(line).foregroundStyle(.secondary)
                }
                if event.isRecurring {
                    Text("Repeats").foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                GridRow {
                    label("Calendar")
                    HStack(spacing: 6) {
                        CalendarColorBar(color: event.color, height: 12)
                        Text(event.calendarTitle)
                    }
                }
                if let location = event.location {
                    GridRow {
                        label("Location")
                        Text(location).textSelection(.enabled)
                    }
                }
                if let url = event.url {
                    GridRow {
                        label("URL")
                        Link(url.absoluteString, destination: url)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            if let notes = event.notes {
                ScrollView {
                    Text(notes)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            }

            if event.isEditable {
                HStack {
                    Spacer()
                    Button("Delete", role: .destructive, action: onDelete)
                    Button("Edit", action: onEdit)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }

    private var whenLines: [String] {
        let calendar = Calendar.autoupdatingCurrent
        let days = event.dayRange(in: calendar)
        let sameDay = days.first == days.last
        if event.isAllDay {
            if sameDay {
                return [event.start.formatted(.dateTime.weekday(.wide).month(.wide).day().year()), "All day"]
            }
            return [(days.first..<days.last).formatted(.interval.month(.abbreviated).day().year()), "All day"]
        }
        if sameDay {
            return [
                event.start.formatted(.dateTime.weekday(.wide).month(.wide).day().year()),
                (event.start..<event.end).formatted(.interval.hour().minute()),
            ]
        }
        return [(event.start..<event.end).formatted(.interval.month(.abbreviated).day().hour().minute())]
    }
}
