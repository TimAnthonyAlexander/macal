import Foundation

/// Reads a day out of palette text such as "next friday", "go to dec 24" or "tomorrow",
/// with `NSDataDetector`.
public enum PaletteDateQuery {
    /// Words that may lead the date and are dropped before detection.
    static let leadingPhrases = ["go to ", "goto ", "jump to ", "show "]

    /// The start of the day the query names, or nil unless the whole query (after an optional
    /// "go to") is a date. "Reply tomorrow" names no day; "tomorrow" does.
    public static func day(in query: String, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        for phrase in leadingPhrases where text.lowercased().hasPrefix(phrase) {
            text = String(text.dropFirst(phrase.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard !text.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
        else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = detector.firstMatch(in: text, options: [], range: range),
              let date = match.date
        else { return nil }
        // Anything outside the detected date has to be punctuation or space.
        let rest = (text as NSString).replacingCharacters(in: match.range, with: "")
        guard rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty
        else { return nil }
        return calendar.startOfDay(for: date)
    }
}
