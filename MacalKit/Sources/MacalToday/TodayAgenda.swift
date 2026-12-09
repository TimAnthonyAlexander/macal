import Foundation

/// One event occurrence as the Today view orders it. Built from the app's calendar events.
public struct AgendaSlot: Sendable, Hashable, Identifiable {
    public var id: String
    public var start: Date
    public var end: Date
    /// All-day events and timed events lasting a day or longer.
    public var isAllDay: Bool

    public init(id: String, start: Date, end: Date, isAllDay: Bool) {
        self.id = id
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
    }
}

/// The rules of the Today agenda: order, the next event, its relative time, and when
/// tomorrow's first event shows.
public enum TodayAgenda {
    /// From this hour (local time) on, tomorrow's first event is shown below today's.
    public static let tomorrowFromHour = 18

    /// The calendar day containing `date`.
    public static func day(of date: Date, calendar: Calendar) -> DateInterval {
        calendar.dateInterval(of: .day, for: date)
            ?? DateInterval(start: calendar.startOfDay(for: date), duration: 24 * 60 * 60)
    }

    /// The calendar day after the one containing `date`.
    public static func dayAfter(_ date: Date, calendar: Calendar) -> DateInterval {
        let today = day(of: date, calendar: calendar)
        return day(of: today.end, calendar: calendar)
    }

    /// All-day slots first, then timed ones by start, then end; ties keep their order.
    public static func ordered(_ slots: [AgendaSlot]) -> [AgendaSlot] {
        let allDay = slots.filter(\.isAllDay)
        let timed = slots.enumerated().filter { !$0.element.isAllDay }.sorted { lhs, rhs in
            if lhs.element.start != rhs.element.start { return lhs.element.start < rhs.element.start }
            if lhs.element.end != rhs.element.end { return lhs.element.end < rhs.element.end }
            return lhs.offset < rhs.offset
        }
        return allDay + timed.map(\.element)
    }

    /// The timed slot to emphasize: the earliest one by start that has not ended at `now`.
    /// Nil when every timed event of the day is over, or there are none.
    public static func next(in slots: [AgendaSlot], now: Date) -> AgendaSlot? {
        ordered(slots).first { !$0.isAllDay && $0.end > now }
    }

    /// Whether tomorrow's first event is shown at `now`.
    public static func showsTomorrow(at now: Date, calendar: Calendar) -> Bool {
        calendar.component(.hour, from: now) >= tomorrowFromHour
    }

    /// Tomorrow's first event, shown from 18:00 on: the earliest timed one, or the first
    /// all-day one when there is no timed event. Nil before 18:00.
    public static func tomorrowFirst(in tomorrow: [AgendaSlot], now: Date, calendar: Calendar) -> AgendaSlot? {
        guard showsTomorrow(at: now, calendar: calendar) else { return nil }
        let ordered = ordered(tomorrow)
        return ordered.first { !$0.isAllDay } ?? ordered.first
    }

    /// "now" while the slot runs, "in 25 min" or "in 1 hr 20 min" before it starts, nil after
    /// it ended. Minutes round up, so a start 30 seconds away reads "in 1 min".
    public static func relativeLabel(for slot: AgendaSlot, now: Date) -> String? {
        if slot.end <= now { return nil }
        if slot.start <= now { return "now" }
        let minutes = Int((slot.start.timeIntervalSince(now) / 60).rounded(.up))
        if minutes < 60 { return "in \(minutes) min" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "in \(hours) hr" : "in \(hours) hr \(rest) min"
    }
}
