import Foundation

/// Picked time ranges as plain lines, for example "Tue, Dec 15, 2:00–3:00 PM (CET)": the date
/// and times in the user's locale, always followed by the time zone.
public struct AvailabilityFormatter {
    public let locale: Locale
    public let timeZone: TimeZone

    private let dateFormatter: DateFormatter
    private let timeFormatter: DateFormatter
    private let timeWithoutPeriod: DateFormatter?
    private let periodFormatter: DateFormatter

    public init(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) {
        self.locale = locale
        self.timeZone = timeZone
        func formatter() -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            return formatter
        }
        dateFormatter = formatter()
        dateFormatter.setLocalizedDateFormatFromTemplate("EEEMMMd")
        timeFormatter = formatter()
        timeFormatter.setLocalizedDateFormatFromTemplate("jmm")
        periodFormatter = formatter()
        periodFormatter.dateFormat = "a"
        let pattern = timeFormatter.dateFormat ?? ""
        if let stripped = Self.removingPeriod(from: pattern) {
            let withoutPeriod = formatter()
            withoutPeriod.dateFormat = stripped
            timeWithoutPeriod = withoutPeriod
        } else {
            timeWithoutPeriod = nil
        }
    }

    /// One line per range, in the order given.
    public func lines(for ranges: [DateInterval]) -> [String] {
        ranges.map(line(for:))
    }

    /// "Tue, Dec 15, 2:00–3:00 PM (CET)". The start drops AM/PM when the end has the same one.
    public func line(for range: DateInterval) -> String {
        let start = range.start, end = range.end
        let startText: String
        if let timeWithoutPeriod, periodFormatter.string(from: start) == periodFormatter.string(from: end) {
            startText = timeWithoutPeriod.string(from: start)
        } else {
            startText = timeFormatter.string(from: start)
        }
        let text = "\(dateFormatter.string(from: start)), \(startText)–\(timeFormatter.string(from: end)) (\(zoneLabel(at: start)))"
        return Self.plainSpaces(text)
    }

    /// A short name for the time zone at `date`: the common abbreviation where one exists
    /// ("CET", "CEST", "EST"), else the offset from GMT ("GMT+9").
    public func zoneLabel(at date: Date) -> String {
        var labels: [String] = []
        for identifier in [locale.identifier, "en_US", "en_GB"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: identifier)
            formatter.timeZone = timeZone
            formatter.dateFormat = "zzz"
            labels.append(formatter.string(from: date))
        }
        if let named = labels.first(where: { !$0.hasPrefix("GMT") && !$0.hasPrefix("UTC") && !$0.isEmpty }) {
            return named
        }
        let offset = labels.first ?? "GMT"
        return offset == "GMT+0" || offset == "UTC" ? "GMT" : offset
    }

    /// `pattern` without its unquoted AM/PM field, or nil when it has none.
    static func removingPeriod(from pattern: String) -> String? {
        var output = ""
        var inQuote = false
        var removed = false
        for character in pattern {
            if character == "'" { inQuote.toggle() }
            if character == "a", !inQuote {
                removed = true
                continue
            }
            output.append(character)
        }
        guard removed else { return nil }
        return output.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{202F}\u{00A0}")))
    }

    /// Narrow and non-breaking spaces from the formatters as plain spaces.
    static func plainSpaces(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }
}
