import Foundation

/// RRULE values for display only: "Every week on Tuesday", "Every 2 weeks on Monday and
/// Wednesday, until Mar 1, 2027". Invitations are never expanded into occurrences here.
public enum RecurrenceRule {
    /// "FREQ=WEEKLY;BYDAY=TU" → ["FREQ": "WEEKLY", "BYDAY": "TU"], names and values uppercased.
    public static func parts(_ rrule: String) -> [String: String] {
        var result: [String: String] = [:]
        for piece in rrule.split(separator: ";") {
            let pair = piece.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            result[pair[0].trimmingCharacters(in: .whitespaces).uppercased()] = pair[1].trimmingCharacters(in: .whitespaces).uppercased()
        }
        return result
    }

    /// The parts of an RRULE a calendar event can carry (EventKit's `EKRecurrenceRule`).
    public struct Pattern: Sendable, Hashable {
        public enum Frequency: String, Sendable, Hashable {
            case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY"
        }

        public struct Day: Sendable, Hashable {
            /// 1 = Sunday … 7 = Saturday, as in `Calendar` and `EKWeekday`.
            public var weekday: Int
            /// 0 for every such day; 1 for the first, -1 for the last, …
            public var ordinal: Int

            public init(weekday: Int, ordinal: Int) {
                self.weekday = weekday
                self.ordinal = ordinal
            }
        }

        public var frequency: Frequency
        public var interval: Int
        public var days: [Day]
        public var monthDays: [Int]
        public var months: [Int]
        public var setPositions: [Int]
        public var count: Int?
        /// The UNTIL value, read in `timeZone` when it has no zone.
        public var until: Date?

        /// Nil for frequencies an event cannot repeat with (hourly and finer) or no FREQ.
        public init?(_ rrule: String, timeZone: TimeZone = .current) {
            let rule = RecurrenceRule.parts(rrule)
            guard let frequency = rule["FREQ"].flatMap(Frequency.init(rawValue:)) else { return nil }
            func numbers(_ name: String) -> [Int] {
                (rule[name] ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            }
            self.frequency = frequency
            interval = max(1, rule["INTERVAL"].flatMap { Int($0) } ?? 1)
            days = (rule["BYDAY"] ?? "").split(separator: ",").compactMap { RecurrenceRule.weekday(String($0)) }
                .map { Day(weekday: $0.weekday, ordinal: $0.ordinal) }
            monthDays = numbers("BYMONTHDAY")
            months = numbers("BYMONTH")
            setPositions = numbers("BYSETPOS")
            count = rule["COUNT"].flatMap { Int($0) }
            until = rule["UNTIL"].flatMap { ICalDateValue($0) }.flatMap { value in
                let zone: TimeZone = if case .dateTime(_, _, _, _, _, _, .utc) = value { TimeZone(identifier: "UTC")! } else { timeZone }
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                return calendar.date(from: value.components)
            }
        }
    }

    /// "-1SU" → (-1, 1), "TU" → (0, 3). Weekday numbers as in `Calendar` (Sunday = 1).
    static func weekday(_ value: String) -> (ordinal: Int, weekday: Int)? {
        let trimmed = value.trimmingCharacters(in: .whitespaces).uppercased()
        guard trimmed.count >= 2 else { return nil }
        let code = String(trimmed.suffix(2))
        let ordinalText = trimmed.dropLast(2)
        guard let weekday = codes.firstIndex(of: code) else { return nil }
        let ordinal = ordinalText.isEmpty ? 0 : Int(ordinalText.replacingOccurrences(of: "+", with: ""))
        guard let ordinal else { return nil }
        return (ordinal, weekday + 1)
    }

    private static let codes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    /// Plain English for an RRULE. `timeZone` is used for an UNTIL date.
    public static func describe(_ rrule: String, locale: Locale = Locale(identifier: "en_US"), timeZone: TimeZone = .current) -> String {
        let rule = parts(rrule)
        let interval = rule["INTERVAL"].flatMap { Int($0) }.map { max(1, $0) } ?? 1
        let unit: (singular: String, plural: String)
        switch rule["FREQ"] {
        case "DAILY": unit = ("day", "days")
        case "WEEKLY": unit = ("week", "weeks")
        case "MONTHLY": unit = ("month", "months")
        case "YEARLY": unit = ("year", "years")
        case "HOURLY": unit = ("hour", "hours")
        case "MINUTELY": unit = ("minute", "minutes")
        default: return "Repeats"
        }
        var text = interval == 1 ? "Every \(unit.singular)" : "Every \(interval) \(unit.plural)"

        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let days = (rule["BYDAY"] ?? "").split(separator: ",").compactMap { weekday(String($0)) }
        if !days.isEmpty {
            let names = days.map { day -> String in
                let name = calendar.weekdaySymbols[day.weekday - 1]
                return day.ordinal == 0 ? name : "the \(ordinalWord(day.ordinal)) \(name)"
            }
            if rule["FREQ"] == "WEEKLY", Set(days.map(\.weekday)) == [2, 3, 4, 5, 6], days.allSatisfy({ $0.ordinal == 0 }) {
                text += " on weekdays"
            } else {
                text += " on " + list(names)
            }
        } else if let monthDays = rule["BYMONTHDAY"] {
            let numbers = monthDays.split(separator: ",").compactMap { Int($0) }
            if !numbers.isEmpty {
                text += " on " + list(numbers.map { $0 < 0 ? ($0 == -1 ? "the last day" : "day \($0)") : "day \($0)" })
            }
        }
        if let month = rule["BYMONTH"].flatMap({ Int($0.split(separator: ",").first ?? "") }), (1...12).contains(month),
           rule["FREQ"] == "YEARLY" {
            text += " in " + calendar.monthSymbols[month - 1]
        }

        if let count = rule["COUNT"].flatMap({ Int($0) }) {
            text += count == 1 ? ", once" : ", \(count) times"
        } else if let until = rule["UNTIL"].flatMap({ ICalDateValue($0) }) {
            let zone: TimeZone = if case .dateTime(_, _, _, _, _, _, .utc) = until { TimeZone(identifier: "UTC")! } else { timeZone }
            var untilCalendar = calendar
            untilCalendar.timeZone = zone
            if let date = untilCalendar.date(from: until.components) {
                let formatter = DateFormatter()
                formatter.locale = locale
                formatter.timeZone = timeZone
                formatter.setLocalizedDateFormatFromTemplate("MMMdyyyy")
                text += ", until " + formatter.string(from: date)
            }
        }
        return text
    }

    private static func ordinalWord(_ value: Int) -> String {
        switch value {
        case 1: "first"
        case 2: "second"
        case 3: "third"
        case 4: "fourth"
        case 5: "fifth"
        case -1: "last"
        case -2: "second to last"
        default: "\(value)."
        }
    }

    private static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: items[0] + " and " + items[1]
        default: items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }
}
