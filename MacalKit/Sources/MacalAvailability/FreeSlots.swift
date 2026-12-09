import Foundation

/// One calendar event as far as availability cares.
public struct BusyEvent: Sendable, Hashable {
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    /// The event's availability is "free": it does not block time.
    public var isFree: Bool
    /// The user declined the invitation.
    public var isDeclined: Bool

    public init(start: Date, end: Date, isAllDay: Bool = false, isFree: Bool = false, isDeclined: Bool = false) {
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.isFree = isFree
        self.isDeclined = isDeclined
    }
}

public struct AvailabilitySlot: Sendable, Hashable, Identifiable {
    public enum State: Sendable, Hashable {
        case free, busy, past
    }

    public var interval: DateInterval
    public var state: State

    public init(interval: DateInterval, state: State) {
        self.interval = interval
        self.state = state
    }

    public var id: Date { interval.start }
}

public struct AvailabilityDay: Sendable, Hashable, Identifiable {
    /// Start of the day.
    public var date: Date
    /// One entry per row of the grid (`AvailabilityGrid.rowMinutes`); nil where that wall-clock
    /// time does not exist on this day (the hour skipped when daylight saving time begins).
    public var slots: [AvailabilitySlot?]

    public init(date: Date, slots: [AvailabilitySlot?]) {
        self.date = date
        self.slots = slots
    }

    public var id: Date { date }
}

/// Working days of consecutive weeks, each cut into slots of the same wall-clock times.
public struct AvailabilityGrid: Sendable, Hashable {
    /// Start of each row in minutes after midnight.
    public var rowMinutes: [Int]
    /// The working days of each week, in calendar order.
    public var weeks: [[AvailabilityDay]]

    public init(rowMinutes: [Int], weeks: [[AvailabilityDay]]) {
        self.rowMinutes = rowMinutes
        self.weeks = weeks
    }

    public var days: [AvailabilityDay] { weeks.flatMap { $0 } }
    public var hasFreeSlot: Bool { days.contains { $0.slots.contains { $0?.state == .free } } }
}

public enum FreeSlots {
    /// The time blocked by `events`: free, declined and all-day events skipped, the rest
    /// sorted and merged where they overlap or touch.
    public static func busyIntervals(_ events: [BusyEvent]) -> [DateInterval] {
        let blocking = events
            .filter { !$0.isAllDay && !$0.isFree && !$0.isDeclined && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        var merged: [DateInterval] = []
        for event in blocking {
            if let last = merged.last, event.start <= last.end {
                if event.end > last.end {
                    merged[merged.count - 1] = DateInterval(start: last.start, end: event.end)
                }
            } else {
                merged.append(DateInterval(start: event.start, end: event.end))
            }
        }
        return merged
    }

    /// Slot starts (minutes after midnight) of a working day: every slot lies entirely
    /// within the working hours.
    public static func rowMinutes(_ settings: AvailabilitySettings) -> [Int] {
        guard settings.slotMinutes > 0, settings.dayEndMinutes > settings.dayStartMinutes else { return [] }
        return Array(stride(
            from: settings.dayStartMinutes,
            through: settings.dayEndMinutes - settings.slotMinutes,
            by: settings.slotMinutes))
    }

    /// Start of the week containing `now` and of the `count - 1` weeks after it.
    public static func weekStarts(containing now: Date, count: Int, calendar: Calendar) -> [Date] {
        let first = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
        return (0..<max(0, count)).compactMap { calendar.date(byAdding: .day, value: 7 * $0, to: first) }
    }

    /// From the start of the week containing `now` to the end of the last of `weeks` weeks.
    public static func queryInterval(now: Date, weeks: Int, calendar: Calendar) -> DateInterval {
        let starts = weekStarts(containing: now, count: max(1, weeks), calendar: calendar)
        let start = starts.first ?? now
        let end = starts.last.flatMap { calendar.date(byAdding: .day, value: 7, to: $0) } ?? start
        return DateInterval(start: start, end: max(start, end))
    }

    /// The working days of this week and the following ones, each slot marked free, busy
    /// (overlaps blocking time) or past (starts before `now`).
    public static func grid(
        settings: AvailabilitySettings, events: [BusyEvent], now: Date, weeks: Int = 2, calendar: Calendar
    ) -> AvailabilityGrid {
        let rows = rowMinutes(settings)
        let busy = busyIntervals(events)
        let slotLength = TimeInterval(settings.slotMinutes * 60)
        let weekDays = weekStarts(containing: now, count: weeks, calendar: calendar).map { weekStart in
            (0..<7).compactMap { offset -> AvailabilityDay? in
                guard let day = calendar.date(byAdding: .day, value: offset, to: weekStart),
                      settings.workdays.contains(calendar.component(.weekday, from: day)) else { return nil }
                let slots = rows.map { minutes -> AvailabilitySlot? in
                    guard let start = wallClock(minutes, on: day, calendar: calendar) else { return nil }
                    let interval = DateInterval(start: start, duration: slotLength)
                    let state: AvailabilitySlot.State =
                        start < now ? .past
                        : busy.contains(where: { $0.start < interval.end && $0.end > interval.start }) ? .busy
                        : .free
                    return AvailabilitySlot(interval: interval, state: state)
                }
                return AvailabilityDay(date: calendar.startOfDay(for: day), slots: slots)
            }
        }
        return AvailabilityGrid(rowMinutes: rows, weeks: weekDays)
    }

    /// `minutes` after midnight on `day` as wall-clock time, or nil when that time does not
    /// exist on that day.
    static func wallClock(_ minutes: Int, on day: Date, calendar: Calendar) -> Date? {
        var components = calendar.dateComponents([.year, .month, .day], from: day)
        components.hour = minutes / 60
        components.minute = minutes % 60
        guard let date = calendar.date(from: components) else { return nil }
        let result = calendar.dateComponents([.day, .hour, .minute], from: date)
        guard result.day == components.day, result.hour == components.hour, result.minute == components.minute
        else { return nil }
        return date
    }
}

public enum SlotMerger {
    /// Picked slots sorted by start; slots on the same day that touch or overlap become one range.
    public static func merge(_ slots: [DateInterval], calendar: Calendar) -> [DateInterval] {
        var merged: [DateInterval] = []
        for slot in slots.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, slot.start <= last.end,
               calendar.isDate(last.start, inSameDayAs: slot.start) {
                if slot.end > last.end {
                    merged[merged.count - 1] = DateInterval(start: last.start, end: slot.end)
                }
            } else {
                merged.append(slot)
            }
        }
        return merged
    }
}
