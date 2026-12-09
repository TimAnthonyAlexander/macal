import Foundation
import MacalKit

extension CalendarMode {
    /// Day columns (day, week) or week rows (month) in view.
    var visibleCount: Int {
        switch self {
        case .day: 1
        case .week: 7
        case .month: 6
        }
    }
}

// MARK: - Day/week layout

/// A timed event clipped to one day column, with its horizontal slot among overlapping events.
struct TimedSegment: Identifiable {
    /// The event and the day the piece is drawn on, so it stays the same while the days scroll.
    let id: String
    let event: CalendarEvent
    /// The day column, as an index into the days the layout was made for.
    var dayIndex: Int
    /// Minutes from the start of the day, 0...1440.
    let startMinute: Double
    let endMinute: Double
    /// True when the segment is the whole event (it does not cross midnight); only these can be
    /// resized. Any segment can be dragged, which moves the whole event.
    let isWholeEvent: Bool
    var column = 0
    var columnCount = 1
}

/// An all-day (or 24 h+) event spanning one or more day columns, placed in a lane.
struct AllDayBar: Identifiable {
    var id: String { event.id }
    let event: CalendarEvent
    var firstDay: Int
    var lastDay: Int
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
                        id: "\(event.id)#\(day.timeIntervalSinceReferenceDate)",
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

    /// Pieces already laid out per day; the bars get their lanes here.
    init(segments: [TimedSegment], bars: [AllDayBar]) {
        self.segments = segments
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

    /// The piece ID of an event's line in one day's cell.
    static func pieceID(eventID: String, on day: Date) -> String {
        "\(eventID)@\(day.timeIntervalSinceReferenceDate)"
    }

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

/// The events of the loaded days (a window around the days in view) laid out once per reload
/// rather than in `body`; the scrolling grids take the days they show from it.
struct CalendarSnapshot {
    let mode: CalendarMode
    /// The loaded days, as `CalendarStrip` day indices.
    let days: Range<Int>
    /// The start of each loaded day.
    let dates: [Date]
    /// Every loaded event, so the selection can follow edits and be dropped when its event is gone.
    let eventsByID: [String: CalendarEvent]
    /// Day/week: the timed pieces of each loaded day, laid out in that day's column.
    private let segmentsByDay: [[TimedSegment]]
    /// Day/week: the all-day bars, with `firstDay`/`lastDay` indexing `dates`.
    private let bars: [AllDayBar]
    /// Month: the events of each loaded day.
    let month: MonthLayout

    init() {
        self.init(mode: .week, days: 0..<0, strip: nil, events: [])
    }

    init(mode: CalendarMode, days: Range<Int>, strip: CalendarStrip?, events: [CalendarEvent]) {
        self.mode = mode
        self.days = days
        dates = strip.map { strip in days.map(strip.day) } ?? []
        eventsByID = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard let calendar = strip?.calendar else {
            segmentsByDay = []
            bars = []
            month = MonthLayout()
            return
        }
        if mode == .month {
            month = MonthLayout(events: events, days: dates, calendar: calendar)
            segmentsByDay = []
            bars = []
        } else {
            let layout = TimeGridLayout(events: events, days: dates, calendar: calendar)
            var byDay = Array(repeating: [TimedSegment](), count: dates.count)
            for segment in layout.segments { byDay[segment.dayIndex].append(segment) }
            segmentsByDay = byDay
            bars = layout.allDayBars
            month = MonthLayout()
        }
    }

    /// The start of strip day `index`, from the loaded days when it is one of them.
    func date(_ index: Int, strip: CalendarStrip) -> Date {
        days.contains(index) ? dates[index - days.lowerBound] : strip.day(index)
    }

    /// The day/week layout of the strip days `shown`, with day indices into them. Unloaded
    /// days are empty.
    func timeGrid(_ shown: Range<Int>, strip: CalendarStrip) -> (days: [Date], layout: TimeGridLayout) {
        let shownDates = shown.map { date($0, strip: strip) }
        guard mode != .month else { return (shownDates, TimeGridLayout()) }
        var segments: [TimedSegment] = []
        for index in shown where days.contains(index) {
            for var segment in segmentsByDay[index - days.lowerBound] {
                segment.dayIndex = index - shown.lowerBound
                segments.append(segment)
            }
        }
        let offset = days.lowerBound - shown.lowerBound
        let shownBars: [AllDayBar] = bars.compactMap { bar in
            let first = max(bar.firstDay + offset, 0), last = min(bar.lastDay + offset, shown.count - 1)
            guard first <= last else { return nil }
            var clipped = bar
            clipped.firstDay = first
            clipped.lastDay = last
            return clipped
        }
        return (shownDates, TimeGridLayout(segments: segments, bars: shownBars))
    }

    /// The event's first drawn piece, as a selection: on a day in `visible` (strip day
    /// indices) when it has one, else on any loaded day; nil when it isn't loaded.
    func piece(forEventID id: String, visible: Range<Int>) -> CalendarSelection? {
        guard let event = eventsByID[id] else { return nil }
        func best(_ indices: [Int]) -> Int? {
            indices.first { visible.contains($0 + days.lowerBound) } ?? indices.first
        }
        if mode == .month {
            let indices = dates.indices.filter { month.eventsByDay[dates[$0]]?.contains { $0.id == id } == true }
            guard let index = best(indices) else { return nil }
            return CalendarSelection(pieceID: MonthLayout.pieceID(eventID: id, on: dates[index]), event: event, day: dates[index])
        }
        if let bar = bars.first(where: { $0.event.id == id }) {
            let first = max(bar.firstDay, visible.lowerBound - days.lowerBound)
            let day = first <= bar.lastDay ? first : bar.firstDay
            return CalendarSelection(pieceID: bar.id, event: event, day: dates[day])
        }
        let indices = segmentsByDay.indices.filter { segmentsByDay[$0].contains { $0.event.id == id } }
        guard let index = best(indices),
              let segment = segmentsByDay[index].first(where: { $0.event.id == id }) else { return nil }
        return CalendarSelection(pieceID: segment.id, event: event, day: dates[index])
    }

    /// True when the piece is still drawn for the same event.
    func contains(pieceID: String, eventID: String) -> Bool {
        if mode == .month {
            return dates.contains { MonthLayout.pieceID(eventID: eventID, on: $0) == pieceID
                && month.eventsByDay[$0]?.contains { $0.id == eventID } == true }
        }
        return bars.contains { $0.id == pieceID && $0.event.id == eventID }
            || segmentsByDay.contains { $0.contains { $0.id == pieceID && $0.event.id == eventID } }
    }
}
