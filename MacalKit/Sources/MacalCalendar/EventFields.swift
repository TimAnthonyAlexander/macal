import Foundation

/// Everything the event view edits, as plain values. The app reads it from and writes it to
/// EventKit; comparing two of them tells which parts to write.
public struct EventFields: Sendable, Hashable {
    public var title: String
    public var isAllDay: Bool
    public var start: Date
    /// For all-day events, any moment on the last day covered (EventKit reports 23:59:59).
    public var end: Date
    public var repeatRule: EventRepeat?
    public var alerts: [EventAlert]
    public var calendarID: String
    public var location: String
    /// The URL as typed; see `EventURL.parse`.
    public var url: String
    public var notes: String

    public init(
        title: String, isAllDay: Bool, start: Date, end: Date, repeatRule: EventRepeat? = nil,
        alerts: [EventAlert] = [], calendarID: String, location: String = "", url: String = "", notes: String = ""
    ) {
        self.title = title
        self.isAllDay = isAllDay
        self.start = start
        self.end = end
        self.repeatRule = repeatRule
        self.alerts = alerts
        self.calendarID = calendarID
        self.location = location
        self.url = url
        self.notes = notes
    }

    public var timing: EventTiming {
        get { EventTiming(start: start, end: end, isAllDay: isAllDay) }
        set {
            start = newValue.start
            end = newValue.end
            isAllDay = newValue.isAllDay
        }
    }

    /// The parts that differ from `old`. Alerts compare as a set; their order does not matter.
    public func changes(from old: EventFields) -> Set<EventField> {
        var result: Set<EventField> = []
        if title != old.title { result.insert(.title) }
        if isAllDay != old.isAllDay || start != old.start || end != old.end { result.insert(.timing) }
        if repeatRule != old.repeatRule { result.insert(.repeatRule) }
        if Set(alerts) != Set(old.alerts) { result.insert(.alerts) }
        if calendarID != old.calendarID { result.insert(.calendar) }
        if location != old.location { result.insert(.location) }
        if url != old.url { result.insert(.url) }
        if notes != old.notes { result.insert(.notes) }
        return result
    }
}

/// A part of an event the event view changes as one unit.
public enum EventField: Sendable, Hashable, CaseIterable {
    /// Start, end and all-day together.
    case timing
    case title, repeatRule, alerts, calendar, location, url, notes
}

/// The two ways a change to a repeating event can apply.
public enum RecurrenceSpan: Sendable, Hashable {
    case thisEvent, futureEvents
}

/// How a change gets saved.
public enum SaveRule: Sendable, Hashable {
    /// Save right away.
    case saveNow
    /// Ask first, offering these spans; nothing is saved until one is chosen.
    case ask([RecurrenceSpan])

    /// Changes to an event that does not repeat save right away. Changes to a repeating one
    /// ask "this event only or all future events", except that a new repeat rule or another
    /// calendar can only apply to the series from here on, so only "all future events" is offered.
    public init(changes: Set<EventField>, isRecurring: Bool) {
        guard isRecurring, !changes.isEmpty else {
            self = .saveNow
            return
        }
        if changes.contains(.repeatRule) || changes.contains(.calendar) {
            self = .ask([.futureEvents])
        } else {
            self = .ask([.thisEvent, .futureEvents])
        }
    }
}

// MARK: - Timing edits

extension EventTiming {
    // All-day results end on the last second of the last day covered, as EventKit reports
    // them, so a date picker on `end` shows the last day.

    /// The timing with its start moved to `newStart`, keeping the length: the same duration
    /// for timed events, the same number of days for all-day events.
    public func movingStart(to newStart: Date, calendar: Calendar) -> EventTiming {
        if isAllDay {
            let days = allDayRange(in: calendar)
            let span = calendar.dateComponents([.day], from: days.first, to: days.last).day ?? 0
            let first = calendar.startOfDay(for: newStart)
            let last = calendar.date(byAdding: .day, value: span, to: first) ?? first
            return Self.allDay(from: first, through: last, calendar: calendar)
        }
        return EventTiming(start: newStart, end: newStart.addingTimeInterval(duration), isAllDay: false)
    }

    /// The timing with its end set to `newEnd`, never before the start. For all-day events
    /// `newEnd`'s day becomes the last day covered.
    public func settingEnd(_ newEnd: Date, calendar: Calendar) -> EventTiming {
        if isAllDay {
            let first = calendar.startOfDay(for: start)
            return Self.allDay(from: first, through: max(first, calendar.startOfDay(for: newEnd)), calendar: calendar)
        }
        return EventTiming(start: start, end: max(start, newEnd), isAllDay: false)
    }

    /// The timing with all-day switched on or off.
    ///
    /// On: the days the event covers. Off: a timed event over the same days keeps its times
    /// when it had any; one that started at midnight becomes one hour at 9:00 on its first day.
    public func settingAllDay(_ allDay: Bool, calendar: Calendar) -> EventTiming {
        guard allDay != isAllDay else { return self }
        let days = allDayRange(in: calendar)
        if allDay {
            return Self.allDay(from: days.first, through: days.last, calendar: calendar)
        }
        if start != days.first {
            return EventTiming(start: start, end: max(start, end), isAllDay: false)
        }
        let nine = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: days.first) ?? days.first
        return EventTiming(start: nine, end: calendar.date(byAdding: .hour, value: 1, to: nine) ?? nine, isAllDay: false)
    }

    private static func allDay(from first: Date, through last: Date, calendar: Calendar) -> EventTiming {
        let next = calendar.date(byAdding: .day, value: 1, to: last) ?? last
        return EventTiming(start: first, end: next.addingTimeInterval(-1), isAllDay: true)
    }
}

// MARK: - URL

/// What was typed in the URL field.
public enum EventURL: Sendable, Hashable {
    /// Nothing: the event has no URL.
    case none
    case url(URL)
    /// Text that is not a web address.
    case invalid

    /// "https://…" and other schemes stay as typed; "example.com/a" gets "https://". Text with
    /// spaces, or with neither a scheme nor a dot, is not a URL.
    public init(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .none
            return
        }
        if trimmed.contains(where: \.isWhitespace) {
            self = .invalid
            return
        }
        // A scheme ("https:", "mailto:"), but not a host with a port ("localhost:8080").
        if let scheme = trimmed.range(of: "^[A-Za-z][A-Za-z0-9+-]*:", options: .regularExpression) {
            let rest = trimmed[scheme.upperBound...]
            if !rest.isEmpty, !rest.allSatisfy(\.isNumber) {
                self = URL(string: trimmed).map(EventURL.url) ?? .invalid
                return
            }
        }
        guard trimmed.contains("."), let url = URL(string: "https://" + trimmed), url.host() != nil else {
            self = .invalid
            return
        }
        self = .url(url)
    }
}
