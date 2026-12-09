import Foundation

/// Turns iCalendar TZIDs into time zones: IANA names, Windows names (Outlook/Exchange, via
/// CLDR's windowsZones mapping bundled with the package), paths ending in an IANA name
/// ("/mozilla.org/20050126_1/Europe/Berlin"), the invite's own VTIMEZONE rules, and
/// "(UTC+01:00) Amsterdam, …" display names as a last resort.
public enum ICalTimeZones {
    /// CLDR windowsZones, territory 001: Windows name → IANA name.
    public static let windowsToIANA: [String: String] = {
        struct File: Decodable { var zones: [String: String] }
        guard let url = Bundle.module.url(forResource: "windowsZones", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
        return file.zones
    }()

    /// The IANA zone for a Windows zone name ("W. Europe Standard Time"), case-insensitive.
    public static func ianaName(forWindowsName name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let exact = windowsToIANA[trimmed] { return exact }
        let lowered = trimmed.lowercased()
        return windowsToIANA.first { $0.key.lowercased() == lowered }?.value
    }

    /// The system zone for a TZID, without looking at VTIMEZONE components.
    public static func timeZone(forTZID tzid: String) -> TimeZone? {
        let trimmed = tzid.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
        guard !trimmed.isEmpty else { return nil }
        if let iana = ianaName(forWindowsName: trimmed), let zone = TimeZone(identifier: iana) { return zone }
        if trimmed.contains("/") || trimmed == "UTC" || trimmed == "GMT", let zone = TimeZone(identifier: trimmed) { return zone }
        // "/mozilla.org/20050126_1/Europe/Berlin", "/softwarestudio.org/Olson_20011030_5/America/New_York"
        let pieces = trimmed.split(separator: "/").map(String.init)
        if pieces.count >= 2 {
            for start in 0..<(pieces.count - 1) {
                let candidate = pieces[start...].joined(separator: "/")
                if TimeZone.knownTimeZoneIdentifiers.contains(candidate), let zone = TimeZone(identifier: candidate) {
                    return zone
                }
            }
        }
        return nil
    }

    /// A fixed offset from a "(UTC+01:00) Amsterdam, Berlin" or "GMT-0500" style name.
    static func fixedOffset(inDisplayName name: String) -> Int? {
        let upper = name.uppercased()
        guard let range = upper.range(of: "UTC") ?? upper.range(of: "GMT") else { return nil }
        let rest = upper[range.upperBound...]
        // "(UTC) Dublin, Edinburgh, Lisbon, London"
        if rest.first == ")" { return 0 }
        guard let sign = rest.first, sign == "+" || sign == "-" else { return nil }
        let digits = rest.dropFirst().prefix { $0.isNumber || $0 == ":" }.replacingOccurrences(of: ":", with: "")
        guard !digits.isEmpty, let value = Int(digits) else { return nil }
        let hours = digits.count <= 2 ? value : value / 100
        let minutes = digits.count <= 2 ? 0 : value % 100
        guard hours <= 14, minutes < 60 else { return nil }
        return (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
    }
}

extension ICalendar {
    /// The absolute time of a date value. DATE values and floating times are read in
    /// `localZone` (the reader's zone).
    public func date(of value: ICalDateValue, localZone: TimeZone) -> Date? {
        switch value {
        case .date:
            return Self.gregorian(localZone).date(from: value.components)
        case .dateTime(_, _, _, _, _, _, let zone):
            switch zone {
            case .utc:
                return Self.gregorian(TimeZone(identifier: "UTC")!).date(from: value.components)
            case .floating:
                return Self.gregorian(localZone).date(from: value.components)
            case .tzid(let id):
                if let system = ICalTimeZones.timeZone(forTZID: id) {
                    return Self.gregorian(system).date(from: value.components)
                }
                let wall = Self.gregorian(TimeZone(identifier: "UTC")!).date(from: value.components)
                if let rules = vTimeZoneRules(id), let wall, let offset = rules.offset(atWallClock: wall) {
                    return wall.addingTimeInterval(TimeInterval(-offset))
                }
                if let offset = ICalTimeZones.fixedOffset(inDisplayName: id), let wall {
                    return wall.addingTimeInterval(TimeInterval(-offset))
                }
                return Self.gregorian(localZone).date(from: value.components)
            }
        }
    }

    /// The zone a date-time was written in, for showing the organizer's time. Nil for DATE,
    /// UTC and floating values and for zones that cannot be resolved.
    public func timeZone(of value: ICalDateValue, at date: Date) -> TimeZone? {
        guard case .dateTime(_, _, _, _, _, _, .tzid(let id)) = value else { return nil }
        if let system = ICalTimeZones.timeZone(forTZID: id) { return system }
        let wall = date
        if let rules = vTimeZoneRules(id), let offset = rules.offset(atUTC: wall) {
            return TimeZone(secondsFromGMT: offset)
        }
        if let offset = ICalTimeZones.fixedOffset(inDisplayName: id) { return TimeZone(secondsFromGMT: offset) }
        return nil
    }

    func vTimeZoneRules(_ tzid: String) -> VTimeZoneRules? {
        let component = timeZones[tzid] ?? timeZones.first { $0.key.caseInsensitiveCompare(tzid) == .orderedSame }?.value
        return component.flatMap(VTimeZoneRules.init)
    }

    static func gregorian(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }
}

/// The STANDARD/DAYLIGHT observances of a VTIMEZONE. Supports what Outlook and Google write:
/// a DTSTART per observance and an optional yearly RRULE with BYMONTH and BYDAY ("-1SU",
/// "2SU") or BYMONTHDAY.
struct VTimeZoneRules {
    struct Observance {
        /// Onset as wall-clock time (read as if UTC), in the offset before the change.
        var start: Date
        var offsetFrom: Int
        var offsetTo: Int
        var rule: [String: String]?
    }

    var observances: [Observance]

    init?(_ component: ICalComponent) {
        let utc = ICalendar.gregorian(TimeZone(identifier: "UTC")!)
        observances = component.components.compactMap { child -> Observance? in
            guard child.name == "STANDARD" || child.name == "DAYLIGHT",
                  let to = child.property("TZOFFSETTO").flatMap({ Self.offset($0.rawValue) }) else { return nil }
            let from = child.property("TZOFFSETFROM").flatMap { Self.offset($0.rawValue) } ?? to
            let start = child.property("DTSTART")
                .flatMap { ICalDateValue($0.rawValue) }
                .flatMap { utc.date(from: $0.components) } ?? Date(timeIntervalSince1970: 0)
            let rule = child.property("RRULE").map { RecurrenceRule.parts($0.rawValue) }
            return Observance(start: start, offsetFrom: from, offsetTo: to, rule: rule)
        }
        guard !observances.isEmpty else { return nil }
    }

    /// "+0100", "-0500", "+053000" in seconds.
    static func offset(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard let sign = value.first, sign == "+" || sign == "-" else { return nil }
        let digits = value.dropFirst()
        guard digits.count == 4 || digits.count == 6, digits.allSatisfy(\.isNumber) else { return nil }
        let numbers = Array(digits)
        let hours = Int(String(numbers[0...1]))!
        let minutes = Int(String(numbers[2...3]))!
        let seconds = digits.count == 6 ? Int(String(numbers[4...5]))! : 0
        return (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60 + seconds)
    }

    /// The UTC offset in effect at a wall-clock time (a Date read as if UTC).
    func offset(atWallClock wall: Date) -> Int? {
        latest(before: wall, shift: { _ in 0 })?.offsetTo
    }

    /// The UTC offset in effect at an absolute time.
    func offset(atUTC date: Date) -> Int? {
        latest(before: date, shift: { $0.offsetFrom })?.offsetTo
    }

    /// The observance with the latest onset at or before `time`. `shift` converts an
    /// onset's wall clock to the time scale of `time`.
    private func latest(before time: Date, shift: (Observance) -> Int) -> Observance? {
        let utc = ICalendar.gregorian(TimeZone(identifier: "UTC")!)
        let year = utc.component(.year, from: time)
        var best: (onset: Date, observance: Observance)?
        for observance in observances {
            for candidateYear in [year - 1, year] {
                guard let wallOnset = onset(of: observance, in: candidateYear, calendar: utc) else { continue }
                let onset = wallOnset.addingTimeInterval(TimeInterval(-shift(observance)))
                if onset <= time, best.map({ onset > $0.onset }) ?? true {
                    best = (onset, observance)
                }
            }
        }
        if let best { return best.observance }
        // Before every onset: the earliest observance's offset before it began.
        guard let earliest = observances.min(by: { $0.start < $1.start }) else { return nil }
        var before = earliest
        before.offsetTo = earliest.offsetFrom
        return before
    }

    private func onset(of observance: Observance, in year: Int, calendar: Calendar) -> Date? {
        let start = observance.start
        let startYear = calendar.component(.year, from: start)
        guard year >= startYear else { return nil }
        guard let rule = observance.rule else { return year == startYear ? start : nil }
        guard rule["FREQ"] == "YEARLY" else { return year == startYear ? start : nil }
        if let until = rule["UNTIL"].flatMap({ ICalDateValue($0) }).flatMap({ calendar.date(from: $0.components) }) {
            if calendar.date(from: DateComponents(year: year, month: 1, day: 1)).map({ $0 > until }) ?? false { return nil }
        }
        let time = calendar.dateComponents([.hour, .minute, .second], from: start)
        let month = rule["BYMONTH"].flatMap { Int($0) } ?? calendar.component(.month, from: start)
        let monthDays = rule["BYMONTHDAY"].map { $0.split(separator: ",").compactMap { Int($0) } } ?? []
        var day: Int?
        if let byDay = rule["BYDAY"], let (ordinal, weekday) = RecurrenceRule.weekday(byDay.split(separator: ",").first.map(String.init) ?? "") {
            let candidates = daysInMonth(year: year, month: month, calendar: calendar).filter { date in
                calendar.component(.weekday, from: date) == weekday
                    && (monthDays.isEmpty || monthDays.contains(calendar.component(.day, from: date)))
            }
            let pick: Date? = switch ordinal {
            case 0: candidates.first
            case let n where n > 0: candidates.count >= n ? candidates[n - 1] : nil
            default: candidates.count >= -ordinal ? candidates[candidates.count + ordinal] : nil
            }
            day = pick.map { calendar.component(.day, from: $0) }
        } else {
            day = monthDays.first ?? calendar.component(.day, from: start)
        }
        guard let day else { return nil }
        let onset = calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: time.hour, minute: time.minute, second: time.second))
        if let onset, let until = rule["UNTIL"].flatMap({ ICalDateValue($0) }).flatMap({ calendar.date(from: $0.components) }), onset > until {
            return nil
        }
        return onset
    }

    private func daysInMonth(year: Int, month: Int, calendar: Calendar) -> [Date] {
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let range = calendar.range(of: .day, in: .month, for: first) else { return [] }
        return range.compactMap { calendar.date(from: DateComponents(year: year, month: month, day: $0)) }
    }
}
