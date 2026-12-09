import Foundation

/// When an event happens, as far as duplicating and pasting care.
///
/// All-day ends follow EventKit: the last second of the last day, or the next midnight. Both
/// mean the day before `end`'s instant is the last day covered.
public struct EventTiming: Sendable, Hashable {
    public var start: Date
    public var end: Date
    public var isAllDay: Bool

    public init(start: Date, end: Date, isAllDay: Bool) {
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
    }

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// Start of the first and last day an all-day event covers.
    func allDayRange(in calendar: Calendar) -> (first: Date, last: Date) {
        let first = calendar.startOfDay(for: start)
        let lastInstant = max(start, end.addingTimeInterval(-1))
        return (first, calendar.startOfDay(for: lastInstant))
    }
}

/// Where duplicated and pasted events go.
public enum EventPlacement {
    /// The timing of a duplicate of `timing`.
    ///
    /// An all-day event is duplicated onto the same days. A timed event keeps its duration and
    /// starts right where the original ends. If that would run past midnight, the copy moves up
    /// so it still ends that day (never starting before the original). A timed event that
    /// already crosses midnight is placed right after it.
    ///
    /// All-day results have `end` at the start of the last day covered, which is what
    /// `CalendarStore.save` expects for all-day drafts.
    public static func duplicate(_ timing: EventTiming, calendar: Calendar) -> EventTiming {
        if timing.isAllDay {
            let days = timing.allDayRange(in: calendar)
            return EventTiming(start: days.first, end: days.last, isAllDay: true)
        }
        let duration = timing.duration
        let day = calendar.startOfDay(for: timing.start)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) else {
            return EventTiming(start: timing.end, end: timing.end.addingTimeInterval(duration), isAllDay: false)
        }
        var start = timing.end
        if timing.end <= dayEnd, start.addingTimeInterval(duration) > dayEnd {
            start = max(timing.start, dayEnd.addingTimeInterval(-duration))
        }
        return EventTiming(start: start, end: start.addingTimeInterval(duration), isAllDay: false)
    }

    /// The timing of `timing` pasted on `day`.
    ///
    /// A timed event keeps its duration and starts at `time` on that day (seconds since the
    /// day's start), or at its own time of day when no time is given. An all-day event starts
    /// on `day` and covers as many days as before; `time` is ignored for it.
    public static func paste(
        _ timing: EventTiming, onDay day: Date, at time: TimeInterval?, calendar: Calendar
    ) -> EventTiming {
        let targetDay = calendar.startOfDay(for: day)
        if timing.isAllDay {
            let days = timing.allDayRange(in: calendar)
            let span = calendar.dateComponents([.day], from: days.first, to: days.last).day ?? 0
            let last = calendar.date(byAdding: .day, value: span, to: targetDay) ?? targetDay
            return EventTiming(start: targetDay, end: last, isAllDay: true)
        }
        let start: Date
        if let time {
            start = targetDay.addingTimeInterval(time)
        } else {
            let clock = calendar.dateComponents([.hour, .minute, .second], from: timing.start)
            start = calendar.date(
                bySettingHour: clock.hour ?? 0, minute: clock.minute ?? 0, second: clock.second ?? 0, of: targetDay
            ) ?? targetDay
        }
        return EventTiming(start: start, end: start.addingTimeInterval(timing.duration), isAllDay: false)
    }

    /// The day a paste goes to: the selected day when there is one, else today when it is
    /// visible, else `shownDay` (the first day of the shown week, or the shown month's first day).
    public static func pasteDay(
        selectedDay: Date?, today: Date, visible: DateInterval, shownDay: Date, calendar: Calendar
    ) -> Date {
        if let selectedDay { return calendar.startOfDay(for: selectedDay) }
        if visible.start <= today && today < visible.end { return calendar.startOfDay(for: today) }
        return calendar.startOfDay(for: shownDay)
    }
}
