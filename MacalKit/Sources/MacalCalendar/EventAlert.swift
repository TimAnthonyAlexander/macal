import Foundation

/// One alert of an event (an `EKAlarm`, without EventKit).
public enum EventAlert: Sendable, Hashable {
    /// Seconds relative to the event's start; negative is before it.
    case relative(TimeInterval)
    /// A fixed moment.
    case absolute(Date)
}

/// The alerts offered in the alert menu.
public enum AlertChoice: Sendable, Hashable, CaseIterable, Identifiable {
    case atTime, minutes5, minutes10, minutes15, minutes30, hour1, hours2, day1, days2

    public var id: Self { self }

    /// Seconds before the start, as a negative offset.
    public var offset: TimeInterval {
        switch self {
        case .atTime: 0
        case .minutes5: -5 * 60
        case .minutes10: -10 * 60
        case .minutes15: -15 * 60
        case .minutes30: -30 * 60
        case .hour1: -3600
        case .hours2: -2 * 3600
        case .day1: -86_400
        case .days2: -2 * 86_400
        }
    }

    public var alert: EventAlert { .relative(offset) }

    public var label: String { EventAlerts.label(for: alert) }
}

/// Reading and changing an event's alert list.
public enum EventAlerts {
    /// True when `alerts` has the alert `choice` stands for.
    public static func contains(_ choice: AlertChoice, in alerts: [EventAlert]) -> Bool {
        alerts.contains(choice.alert)
    }

    /// Adds the choice's alert when it is missing, else removes it. More than one alert is allowed.
    public static func toggling(_ choice: AlertChoice, in alerts: [EventAlert]) -> [EventAlert] {
        if alerts.contains(choice.alert) {
            return alerts.filter { $0 != choice.alert }
        }
        return sorted(alerts + [choice.alert])
    }

    /// Alerts closest to the event first; fixed-time alerts last, earliest first.
    public static func sorted(_ alerts: [EventAlert]) -> [EventAlert] {
        alerts.sorted { lhs, rhs in
            switch (lhs, rhs) {
            case (.relative(let left), .relative(let right)): left > right
            case (.absolute(let left), .absolute(let right)): left < right
            case (.relative, .absolute): true
            case (.absolute, .relative): false
            }
        }
    }

    /// "At time of event", "15 minutes before", "1 day before", "2 hours after", or the date of
    /// a fixed-time alert.
    public static func label(for alert: EventAlert, locale: Locale = .autoupdatingCurrent) -> String {
        switch alert {
        case .absolute(let date):
            return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
        case .relative(let offset):
            let seconds = Int(abs(offset).rounded())
            if seconds < 60 { return "At time of event" }
            let side = offset < 0 ? "before" : "after"
            let amount: String
            if seconds % 86_400 == 0 {
                amount = plural(seconds / 86_400, "day")
            } else if seconds % 3600 == 0 {
                amount = plural(seconds / 3600, "hour")
            } else {
                amount = plural(seconds / 60, "minute")
            }
            return "\(amount) \(side)"
        }
    }

    /// The alert menu's label: "None", one alert's label, or several joined by commas.
    public static func summary(_ alerts: [EventAlert], locale: Locale = .autoupdatingCurrent) -> String {
        guard !alerts.isEmpty else { return "None" }
        return sorted(alerts).map { label(for: $0, locale: locale) }.joined(separator: ", ")
    }

    private static func plural(_ count: Int, _ unit: String) -> String {
        count == 1 ? "1 \(unit)" : "\(count) \(unit)s"
    }
}
