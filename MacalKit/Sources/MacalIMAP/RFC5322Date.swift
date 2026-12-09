import Foundation

/// Lenient parser for RFC 5322 `Date:` values as they appear in real mail, including the
/// obsolete forms: optional weekday, 2- and 3-digit years, missing seconds, named zones,
/// trailing comments, `9-Dec-2025`, asctime order (`Tue Dec  9 14:03:22 2025`) and ISO 8601.
public enum RFC5322Date {
    public static func parse(_ value: String) -> Date? {
        let stripped = removeComments(value).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        if let date = parseTokens(tokenize(stripped)) { return date }
        return parseISO8601(stripped)
    }

    // MARK: - Tokens

    private static func removeComments(_ value: String) -> String {
        var result = ""
        var depth = 0
        var escaped = false
        for character in value {
            if escaped {
                escaped = false
                if depth == 0 { result.append(character) }
                continue
            }
            switch character {
            case "\\" where depth > 0: escaped = true
            case "(": depth += 1
            case ")" where depth > 0: depth -= 1
            default: if depth == 0 { result.append(character) }
            }
        }
        return result
    }

    private static func tokenize(_ value: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        var tokens: [String] = []
        for raw in value.components(separatedBy: separators) where !raw.isEmpty {
            // "9-Dec-2025" → "9", "Dec", "2025". Leave "-0500" and "14:03:22-0500" for later.
            if raw.contains(where: \.isLetter), raw.dropFirst().contains("-") {
                tokens.append(contentsOf: raw.split(separator: "-").map(String.init))
            } else if raw.contains(":"), let signIndex = raw.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) {
                tokens.append(String(raw[..<signIndex]))
                tokens.append(String(raw[signIndex...]))
            } else {
                tokens.append(raw)
            }
        }
        return tokens
    }

    // MARK: - Fields

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Offsets in minutes for named zones (RFC 5322 section 4.3 plus common non-standard ones).
    private static let namedZones: [String: Int] = [
        "UT": 0, "UTC": 0, "GMT": 0, "Z": 0, "WET": 0,
        "EST": -300, "EDT": -240, "CST": -360, "CDT": -300,
        "MST": -420, "MDT": -360, "PST": -480, "PDT": -420,
        "AKST": -540, "AKDT": -480, "HST": -600,
        "CET": 60, "CEST": 120, "MET": 60, "MEST": 120, "MEZ": 60, "MESZ": 120,
        "BST": 60, "WEST": 60, "EET": 120, "EEST": 180, "MSK": 180,
        "JST": 540, "KST": 540, "AEST": 600, "AEDT": 660, "NZST": 720, "NZDT": 780,
    ]

    private static func parseTokens(_ tokens: [String]) -> Date? {
        var day: Int?
        var month: Int?
        var year: Int?
        var time: (hour: Int, minute: Int, second: Int)?
        var zoneMinutes: Int?

        for token in tokens {
            if let first = token.first, first == "+" || first == "-" {
                if zoneMinutes == nil { zoneMinutes = parseNumericZone(token) }
            } else if token.contains(":") {
                if time == nil { time = parseTime(token) }
            } else if token.allSatisfy(\.isASCIIDigit) {
                guard let number = Int(token) else { continue }
                if day == nil, token.count <= 2, (1...31).contains(number) {
                    day = number
                } else if year == nil {
                    year = normalizeYear(number, digits: token.count)
                }
            } else {
                let lower = token.lowercased()
                if month == nil, lower.count >= 3, lower.allSatisfy(\.isLetter),
                   let index = months.firstIndex(of: String(lower.prefix(3))) {
                    month = index + 1
                } else if zoneMinutes == nil, let offset = namedZones[token.uppercased()] {
                    zoneMinutes = offset
                } else if zoneMinutes == nil, token.count == 1, token.first!.isLetter {
                    zoneMinutes = 0  // Military zones are unreliable; RFC 5322 says treat as -0000.
                }
            }
        }

        guard let day, let month, let year else { return nil }
        let (hour, minute, second) = time ?? (0, 0, 0)
        guard (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = min(second, 59)
        guard components.isValidDate(in: calendar), let utc = calendar.date(from: components) else { return nil }
        return utc.addingTimeInterval(TimeInterval(-(zoneMinutes ?? 0) * 60))
    }

    private static func parseTime(_ token: String) -> (Int, Int, Int)? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let numbers = parts.map { Int($0.prefix { $0.isASCIIDigit }) }
        guard let hour = numbers[0], let minute = numbers[1] else { return nil }
        let second = parts.count == 3 ? (numbers[2] ?? 0) : 0
        return (hour, minute, second)
    }

    private static func parseNumericZone(_ token: String) -> Int? {
        let sign = token.first == "-" ? -1 : 1
        let digits = token.dropFirst().filter(\.isASCIIDigit)
        guard digits.count == 4 || digits.count == 2, let value = Int(digits) else { return nil }
        let hours = digits.count == 4 ? value / 100 : value
        let minutes = digits.count == 4 ? value % 100 : 0
        guard hours <= 14, minutes < 60 else { return nil }
        return sign * (hours * 60 + minutes)
    }

    private static func normalizeYear(_ year: Int, digits: Int) -> Int {
        switch digits {
        case 1, 2: year < 50 ? 2000 + year : 1900 + year
        case 3: 1900 + year
        default: year
        }
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
