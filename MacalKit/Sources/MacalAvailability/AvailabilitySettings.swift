import Foundation

/// Working hours and slot length for Insert Availability.
public struct AvailabilitySettings: Sendable, Hashable {
    /// Start of the working day, in minutes after midnight (wall clock).
    public var dayStartMinutes: Int
    /// End of the working day, in minutes after midnight (wall clock).
    public var dayEndMinutes: Int
    /// Working days as `Calendar` weekday numbers: 1 is Sunday, 2 Monday, 7 Saturday.
    public var workdays: Set<Int>
    /// Length of one offered slot in minutes: 30, 60 or 90.
    public var slotMinutes: Int

    public init(dayStartMinutes: Int, dayEndMinutes: Int, workdays: Set<Int>, slotMinutes: Int) {
        self.dayStartMinutes = dayStartMinutes
        self.dayEndMinutes = dayEndMinutes
        self.workdays = workdays
        self.slotMinutes = slotMinutes
    }

    /// 9:00 to 18:00, Monday to Friday, 30-minute slots.
    public static let standard = AvailabilitySettings(
        dayStartMinutes: 9 * 60, dayEndMinutes: 18 * 60, workdays: [2, 3, 4, 5, 6], slotMinutes: 30)

    public static let slotLengths = [30, 60, 90]

    /// UserDefaults keys. Values are integers, except `workdays` (see `workdaysString`).
    public enum Key {
        public static let dayStart = "availability.dayStartMinutes"
        public static let dayEnd = "availability.dayEndMinutes"
        public static let workdays = "availability.workdays"
        public static let slotMinutes = "availability.slotMinutes"
    }

    /// Settings from stored values; anything missing or invalid falls back to `standard`, and
    /// working hours that end before they start fall back as a whole.
    public init(dayStart: Int?, dayEnd: Int?, workdays: String?, slotMinutes: Int?) {
        let standard = Self.standard
        var start = dayStart.flatMap { (0..<24 * 60).contains($0) ? $0 : nil } ?? standard.dayStartMinutes
        var end = dayEnd.flatMap { (1...24 * 60).contains($0) ? $0 : nil } ?? standard.dayEndMinutes
        if end <= start {
            start = standard.dayStartMinutes
            end = standard.dayEndMinutes
        }
        self.init(
            dayStartMinutes: start,
            dayEndMinutes: end,
            workdays: workdays.map(Self.workdays(from:)) ?? standard.workdays,
            slotMinutes: slotMinutes.flatMap { Self.slotLengths.contains($0) ? $0 : nil } ?? standard.slotMinutes
        )
    }

    /// The settings stored in `defaults` under `Key`.
    public init(defaults: UserDefaults) {
        self.init(
            dayStart: defaults.object(forKey: Key.dayStart) as? Int,
            dayEnd: defaults.object(forKey: Key.dayEnd) as? Int,
            workdays: defaults.string(forKey: Key.workdays),
            slotMinutes: defaults.object(forKey: Key.slotMinutes) as? Int)
    }

    /// "2,3,4,5,6" for Monday to Friday.
    public static func workdaysString(_ days: Set<Int>) -> String {
        days.sorted().map(String.init).joined(separator: ",")
    }

    public static func workdays(from string: String) -> Set<Int> {
        Set(string.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { (1...7).contains($0) })
    }
}
