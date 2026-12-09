import Foundation

/// A date or time found in message text.
public struct DetectedDate: Sendable, Hashable {
    /// UTF-16 range in the searched text.
    public var range: NSRange
    public var date: Date
    /// Length of a detected range ("2:00–3:00 PM"), else 0.
    public var duration: TimeInterval
    /// False for a bare day ("Dec 15"), which becomes an all-day event.
    public var hasTime: Bool

    public init(range: NSRange, date: Date, duration: TimeInterval, hasTime: Bool) {
        self.range = range
        self.date = date
        self.duration = duration
        self.hasTime = hasTime
    }

    public var link: DateLink { DateLink(start: date, duration: duration, hasTime: hasTime) }
}

/// What a clicked date in a message points to; travels as an `x-macal-date:` URL.
public struct DateLink: Sendable, Hashable {
    public static let scheme = "x-macal-date"

    public var start: Date
    public var duration: TimeInterval
    public var hasTime: Bool

    public init(start: Date, duration: TimeInterval, hasTime: Bool) {
        self.start = start
        self.duration = duration
        self.hasTime = hasTime
    }

    /// x-macal-date:1765803600?duration=3600&time=1
    public var url: URL {
        let seconds = Int64(start.timeIntervalSince1970.rounded())
        return URL(string: "\(Self.scheme):\(seconds)?duration=\(Int(duration.rounded()))&time=\(hasTime ? 1 : 0)")!
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let seconds = Int64(components.path) else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> Int? { items.first { $0.name == name }?.value.flatMap { Int($0) } }
        self.init(
            start: Date(timeIntervalSince1970: TimeInterval(seconds)),
            duration: TimeInterval(max(0, value("duration") ?? 0)),
            hasTime: value("time") != 0
        )
    }

}

public enum DateDetection {
    public struct Result: Sendable {
        public var links: [(range: NSRange, url: URL)]
        public var dates: [DetectedDate]
    }

    /// Links and dates in `text`. They never overlap: where a link contains something that
    /// reads as a date, only the link is reported.
    public static func detect(in text: String) -> Result {
        var result = Result(links: [], dates: [])
        guard let detector else { return result }
        let nsText = text as NSString
        let matches = detector.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        let linkRanges = matches.filter { $0.resultType == .link }.map(\.range)
        for match in matches {
            if match.resultType == .link, let url = match.url {
                result.links.append((match.range, url))
            } else if match.resultType == .date, let date = match.date,
                      !linkRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                let matched = nsText.substring(with: match.range)
                result.dates.append(DetectedDate(
                    range: match.range, date: date, duration: max(0, match.duration),
                    hasTime: match.duration > 0 || mentionsTime(matched)))
            }
        }
        return result
    }

    /// Dates only.
    public static func dates(in text: String) -> [DetectedDate] {
        detect(in: text).dates
    }

    /// Whether the matched text names a time of day, not only a day.
    static func mentionsTime(_ text: String) -> Bool {
        text.range(of: timePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let timePattern =
        #"\d{1,2}[:.]\d{2}|\d\s*(a\.?m\.?|p\.?m\.?|uhr\b|h\b|o'clock)|\b(at|um)\s+\d{1,2}\b|\b(noon|midnight|mittags?|tonight|morning|afternoon|evening)\b"#

    /// One detector for every call: NSRegularExpression and its subclasses are immutable and
    /// thread-safe, and building one is slow (an HTML body runs it once per text run).
    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.date.rawValue)
}
