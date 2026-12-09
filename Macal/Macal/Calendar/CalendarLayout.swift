import Foundation

/// Which days are on screen, derived from the mode and an anchor date.
struct CalendarRange: Equatable {
    let mode: CalendarMode
    let anchor: Date
    let calendar: Calendar

    /// The days shown as columns (day/week) or cells (month, always 6 weeks).
    var days: [Date] {
        let start = interval.start
        let count: Int = switch mode {
        case .day: 1
        case .week: 7
        case .month: 42
        }
        return (0..<count).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    /// The queried interval. Month mode covers the full 6-week grid, including adjacent months.
    var interval: DateInterval {
        switch mode {
        case .day:
            let start = calendar.startOfDay(for: anchor)
            return DateInterval(start: start, end: calendar.date(byAdding: .day, value: 1, to: start) ?? start)
        case .week:
            return calendar.dateInterval(of: .weekOfYear, for: anchor)
                ?? DateInterval(start: calendar.startOfDay(for: anchor), duration: 7 * 86_400)
        case .month:
            let monthStart = calendar.dateInterval(of: .month, for: anchor)?.start ?? anchor
            let gridStart = calendar.dateInterval(of: .weekOfYear, for: monthStart)?.start ?? monthStart
            let gridEnd = calendar.date(byAdding: .day, value: 42, to: gridStart) ?? gridStart
            return DateInterval(start: gridStart, end: gridEnd)
        }
    }

    var title: String {
        switch mode {
        case .day:
            return anchor.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        case .week:
            let interval = interval
            let lastDay = calendar.date(byAdding: .day, value: 6, to: interval.start) ?? interval.end
            return (interval.start..<lastDay).formatted(.interval.month(.abbreviated).day().year())
        case .month:
            return anchor.formatted(.dateTime.month(.wide).year())
        }
    }

    func stepped(by direction: Int) -> CalendarRange {
        let component: Calendar.Component = switch mode {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        }
        let next = calendar.date(byAdding: component, value: direction, to: anchor) ?? anchor
        return CalendarRange(mode: mode, anchor: next, calendar: calendar)
    }

    func isInDisplayedMonth(_ day: Date) -> Bool {
        calendar.isDate(day, equalTo: anchor, toGranularity: .month)
    }
}

// MARK: - Day/week layout

/// A timed event clipped to one day column, with its horizontal slot among overlapping events.
struct TimedSegment: Identifiable {
    let id: String
    let event: CalendarEvent
    let dayIndex: Int
    /// Minutes from the start of the day, 0...1440.
    let startMinute: Double
    let endMinute: Double
    /// True when the segment is the whole event (it does not cross midnight); only these can be dragged.
    let isWholeEvent: Bool
    var column = 0
    var columnCount = 1
}

/// An all-day (or 24 h+) event spanning one or more day columns, placed in a lane.
struct AllDayBar: Identifiable {
    var id: String { event.id }
    let event: CalendarEvent
    let firstDay: Int
    let lastDay: Int
    var lane = 0
}

struct TimeGridLayout {
    var segments: [TimedSegment] = []
    var allDayBars: [AllDayBar] = []
    var laneCount = 0

    /// Shortest visual duration, so tiny events stay readable and overlap math matches what is drawn.
    static let minimumVisibleMinutes: Double = 20

    init() {}

    init(events: [CalendarEvent], days: [Date], calendar: Calendar) {
        var bars: [AllDayBar] = []
        var perDay: [[TimedSegment]] = Array(repeating: [], count: days.count)
        let dayIndex = Dictionary(uniqueKeysWithValues: days.enumerated().map { ($1, $0) })

        for event in events {
            if event.belongsInAllDayRow {
                let range = event.dayRange(in: calendar)
                let first = days.firstIndex { $0 >= range.first } ?? days.count
                let last = days.lastIndex { $0 <= range.last } ?? -1
                if first <= last {
                    bars.append(AllDayBar(event: event, firstDay: first, lastDay: last))
                }
                continue
            }
            let range = event.dayRange(in: calendar)
            var day = range.first
            while day <= range.last {
                if let index = dayIndex[day] {
                    let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) ?? day
                    let start = max(event.start, day)
                    let end = min(event.end, dayEnd)
                    perDay[index].append(TimedSegment(
                        id: "\(event.id)#\(index)",
                        event: event,
                        dayIndex: index,
                        startMinute: start.timeIntervalSince(day) / 60,
                        endMinute: min(1440, end.timeIntervalSince(day) / 60),
                        isWholeEvent: start == event.start && end == event.end
                    ))
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }

        segments = perDay.flatMap { Self.assignColumns($0) }
        (allDayBars, laneCount) = Self.assignLanes(bars)
    }

    /// Greedy column packing within clusters of transitively overlapping events.
    private static func assignColumns(_ input: [TimedSegment]) -> [TimedSegment] {
        let sorted = input.sorted {
            $0.startMinute != $1.startMinute
                ? $0.startMinute < $1.startMinute
                : $0.endMinute > $1.endMinute
        }
        var result: [TimedSegment] = []
        var cluster: [TimedSegment] = []
        var columnEnds: [Double] = []
        var clusterEnd = -Double.infinity

        func flush() {
            let count = columnEnds.count
            result += cluster.map { var segment = $0; segment.columnCount = count; return segment }
            cluster.removeAll()
            columnEnds.removeAll()
        }

        for var segment in sorted {
            let visibleEnd = max(segment.endMinute, segment.startMinute + minimumVisibleMinutes)
            if segment.startMinute >= clusterEnd { flush() }
            if let free = columnEnds.firstIndex(where: { $0 <= segment.startMinute }) {
                segment.column = free
                columnEnds[free] = visibleEnd
            } else {
                segment.column = columnEnds.count
                columnEnds.append(visibleEnd)
            }
            clusterEnd = cluster.isEmpty ? visibleEnd : max(clusterEnd, visibleEnd)
            cluster.append(segment)
        }
        flush()
        return result
    }

    private static func assignLanes(_ input: [AllDayBar]) -> ([AllDayBar], Int) {
        let sorted = input.sorted {
            $0.firstDay != $1.firstDay
                ? $0.firstDay < $1.firstDay
                : ($0.lastDay - $0.firstDay) > ($1.lastDay - $1.firstDay)
        }
        var laneEnds: [Int] = []
        var result: [AllDayBar] = []
        for var bar in sorted {
            if let free = laneEnds.firstIndex(where: { $0 < bar.firstDay }) {
                bar.lane = free
                laneEnds[free] = bar.lastDay
            } else {
                bar.lane = laneEnds.count
                laneEnds.append(bar.lastDay)
            }
            result.append(bar)
        }
        return (result, laneEnds.count)
    }
}

// MARK: - Month layout

struct MonthLayout {
    /// Events per day, keyed by start of day. All-day first, then by start time.
    var eventsByDay: [Date: [CalendarEvent]] = [:]

    init() {}

    init(events: [CalendarEvent], days: [Date], calendar: Calendar) {
        guard let firstDay = days.first, let lastDay = days.last else { return }
        for event in events {
            let range = event.dayRange(in: calendar)
            var day = max(range.first, firstDay)
            let last = min(range.last, lastDay)
            while day <= last {
                eventsByDay[day, default: []].append(event)
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }
        for key in eventsByDay.keys {
            eventsByDay[key]?.sort { lhs, rhs in
                if lhs.belongsInAllDayRow != rhs.belongsInAllDayRow { return lhs.belongsInAllDayRow }
                return lhs.start < rhs.start
            }
        }
    }
}

/// Everything the grids draw for one range, computed once per reload rather than in `body`.
struct CalendarSnapshot {
    var range: CalendarRange?
    var timeGrid = TimeGridLayout()
    var month = MonthLayout()

    init() {}

    init(range: CalendarRange, events: [CalendarEvent]) {
        self.range = range
        let days = range.days
        if range.mode == .month {
            month = MonthLayout(events: events, days: days, calendar: range.calendar)
        } else {
            timeGrid = TimeGridLayout(events: events, days: days, calendar: range.calendar)
        }
    }
}
