import Foundation

/// How an event repeats: the parts of an `EKRecurrenceRule`, without EventKit.
public struct EventRepeat: Sendable, Hashable {
    public enum Frequency: Sendable, Hashable, CaseIterable {
        case daily, weekly, monthly, yearly

        /// "day" or "days", for "Every 2 days".
        public func unit(plural: Bool) -> String {
            switch self {
            case .daily: plural ? "days" : "day"
            case .weekly: plural ? "weeks" : "week"
            case .monthly: plural ? "months" : "month"
            case .yearly: plural ? "years" : "year"
            }
        }
    }

    public enum End: Sendable, Hashable {
        case never
        /// The last moment an occurrence may start.
        case on(Date)
        /// The number of occurrences.
        case after(Int)
    }

    public struct Day: Sendable, Hashable {
        /// 1 = Sunday … 7 = Saturday, as in `Calendar` and `EKWeekday`.
        public var weekday: Int
        /// 0 for every such day; 1 for the first, -1 for the last, …
        public var ordinal: Int

        public init(weekday: Int, ordinal: Int = 0) {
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
    public var end: End

    public init(
        frequency: Frequency, interval: Int = 1, days: [Day] = [], monthDays: [Int] = [], months: [Int] = [],
        setPositions: [Int] = [], end: End = .never
    ) {
        self.frequency = frequency
        self.interval = interval
        self.days = days
        self.monthDays = monthDays
        self.months = months
        self.setPositions = setPositions
        self.end = end
    }

    /// Plain English: "Every 2 weeks on Monday and Wednesday, until Mar 1, 2027".
    /// Weekday and month names are English like the rest of the UI; the until date follows `locale`.
    public func describe(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var text = interval <= 1 ? "Every \(frequency.unit(plural: false))" : "Every \(interval) \(frequency.unit(plural: true))"
        var english = Calendar(identifier: .gregorian)
        english.locale = Locale(identifier: "en_US")

        if !days.isEmpty {
            if frequency == .weekly, Set(days.map(\.weekday)) == [2, 3, 4, 5, 6], days.allSatisfy({ $0.ordinal == 0 }) {
                text += " on weekdays"
            } else {
                let names = Self.sortedDays(days).map { day -> String in
                    let name = english.weekdaySymbols[(day.weekday - 1 + 7) % 7]
                    return day.ordinal == 0 ? name : "the \(Self.ordinalWord(day.ordinal)) \(name)"
                }
                text += " on " + Self.list(names)
            }
        } else if !monthDays.isEmpty {
            text += " on " + Self.list(monthDays.map { $0 == -1 ? "the last day" : "day \($0)" })
        }
        if frequency == .yearly, !months.isEmpty {
            text += " in " + Self.list(months.sorted().filter { (1...12).contains($0) }.map { english.monthSymbols[$0 - 1] })
        }

        switch end {
        case .never:
            break
        case .after(let count):
            text += count == 1 ? ", once" : ", \(count) times"
        case .on(let date):
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale)
            style.timeZone = timeZone
            text += ", until " + date.formatted(style)
        }
        return text
    }

    /// Weekdays in calendar order starting on Monday, as people read them.
    static func sortedDays(_ days: [Day]) -> [Day] {
        days.sorted { lhs, rhs in
            let left = (lhs.weekday + 5) % 7, right = (rhs.weekday + 5) % 7
            return left != right ? left < right : lhs.ordinal < rhs.ordinal
        }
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

/// The repeat menu: none, the four simple repeats, and custom.
public enum RepeatChoice: Sendable, Hashable, CaseIterable, Identifiable {
    case none, daily, weekly, monthly, yearly, custom

    public var id: Self { self }

    public var label: String {
        switch self {
        case .none: "None"
        case .daily: "Every Day"
        case .weekly: "Every Week"
        case .monthly: "Every Month"
        case .yearly: "Every Year"
        case .custom: "Custom…"
        }
    }

    /// The menu item a rule shows as: a simple repeat when it is one (every 1 unit, no
    /// specific days, no end), else custom.
    public init(_ rule: EventRepeat?) {
        guard let rule else {
            self = .none
            return
        }
        guard rule.interval <= 1, rule.days.isEmpty, rule.monthDays.isEmpty, rule.months.isEmpty,
              rule.setPositions.isEmpty, rule.end == .never else {
            self = .custom
            return
        }
        self = switch rule.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        }
    }

    /// The rule for a simple repeat; nil for none and custom.
    public var rule: EventRepeat? {
        switch self {
        case .none, .custom: nil
        case .daily: EventRepeat(frequency: .daily)
        case .weekly: EventRepeat(frequency: .weekly)
        case .monthly: EventRepeat(frequency: .monthly)
        case .yearly: EventRepeat(frequency: .yearly)
        }
    }
}

/// The custom repeat form: every N units, weekdays for weekly repeats, and how it ends.
public struct CustomRepeat: Sendable, Hashable {
    public enum EndKind: Sendable, Hashable, CaseIterable, Identifiable {
        case never, onDate, afterCount

        public var id: Self { self }

        public var label: String {
            switch self {
            case .never: "Never"
            case .onDate: "On Date"
            case .afterCount: "After"
            }
        }
    }

    public var frequency: EventRepeat.Frequency
    public var interval: Int
    /// 1 = Sunday … 7 = Saturday. Used for weekly repeats only.
    public var weekdays: Set<Int>
    public var endKind: EndKind
    public var endDate: Date
    public var count: Int

    public static let intervalRange = 1...999
    public static let countRange = 1...999

    /// The form for `rule`, or for a weekly repeat on the start's weekday when there is no rule.
    public init(rule: EventRepeat?, start: Date, calendar: Calendar) {
        let weekday = calendar.component(.weekday, from: start)
        frequency = rule?.frequency ?? .weekly
        interval = min(max(rule?.interval ?? 1, Self.intervalRange.lowerBound), Self.intervalRange.upperBound)
        let ruleDays = Set((rule?.days ?? []).filter { $0.ordinal == 0 }.map(\.weekday))
        weekdays = ruleDays.isEmpty ? [weekday] : ruleDays
        let defaultEnd = calendar.date(byAdding: .month, value: 1, to: calendar.startOfDay(for: start)) ?? start
        switch rule?.end ?? .never {
        case .never:
            endKind = .never
            endDate = defaultEnd
            count = 10
        case .on(let date):
            endKind = .onDate
            endDate = calendar.startOfDay(for: date)
            count = 10
        case .after(let occurrences):
            endKind = .afterCount
            endDate = defaultEnd
            count = min(max(occurrences, Self.countRange.lowerBound), Self.countRange.upperBound)
        }
    }

    /// True when the form can show `rule` without losing anything (no month days, months,
    /// positions, or "the second Tuesday"-style days, and specific days only for weekly repeats).
    public static func fits(_ rule: EventRepeat) -> Bool {
        rule.monthDays.isEmpty && rule.months.isEmpty && rule.setPositions.isEmpty
            && rule.days.allSatisfy { $0.ordinal == 0 }
            && (rule.frequency == .weekly || rule.days.isEmpty)
    }

    /// The rule the form describes for an event starting at `start`.
    ///
    /// The interval and count are clamped to their ranges. Weekdays apply to weekly repeats
    /// only; none, or only the start's own weekday, means "on the start's weekday", which is
    /// how a plain weekly rule repeats anyway. An end date ends after the last occurrence that
    /// starts on that day, and never before the start's day.
    public func rule(start: Date, calendar: Calendar) -> EventRepeat {
        let clampedInterval = min(max(interval, Self.intervalRange.lowerBound), Self.intervalRange.upperBound)
        var days: [EventRepeat.Day] = []
        if frequency == .weekly {
            let weekday = calendar.component(.weekday, from: start)
            let valid = weekdays.filter { (1...7).contains($0) }
            if !valid.isEmpty, valid != [weekday] {
                days = EventRepeat.sortedDays(valid.map { EventRepeat.Day(weekday: $0) })
            }
        }
        let end: EventRepeat.End
        switch endKind {
        case .never:
            end = .never
        case .onDate:
            let lastDay = max(calendar.startOfDay(for: endDate), calendar.startOfDay(for: start))
            let nextDay = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay
            end = .on(nextDay.addingTimeInterval(-1))
        case .afterCount:
            end = .after(min(max(count, Self.countRange.lowerBound), Self.countRange.upperBound))
        }
        return EventRepeat(frequency: frequency, interval: clampedInterval, days: days, end: end)
    }
}
