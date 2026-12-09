import Foundation

/// Where a search looks.
public enum SearchScope: Sendable, Hashable {
    /// Every account's folders with this role (the unified Inbox, Sent, Junk).
    case role(FolderRole)
    /// One folder, by `MailFolder.id`.
    case folder(String)
    /// Every cached folder of every account.
    case allMail
}

/// What the user typed into a search field, and where to look.
///
/// Syntax: words and `"quoted phrases"` match the subject, sender and recipient names and
/// addresses, the preview and downloaded bodies. Operators narrow the result:
/// `from:` `to:` (To and Cc) `subject:` `has:attachment` `is:unread` `is:flagged`
/// `before:YYYY-MM-DD` (earlier than that day) and `after:YYYY-MM-DD` (that day or later).
/// Operator values may be quoted: `from:"Anna Müller"`. Matching ignores case and diacritics.
public struct SearchQuery: Sendable, Hashable {
    public var text: String
    public var scope: SearchScope

    public init(_ text: String, scope: SearchScope) {
        self.text = text
        self.scope = scope
    }

    public var parsed: ParsedSearchQuery { SearchQueryParser.parse(text) }
}

/// A calendar day from a `before:` or `after:` operator.
public struct SearchDay: Sendable, Hashable, Comparable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Midnight at the start of the day in `calendar`'s time zone.
    public func start(in calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day))
    }

    public static func < (lhs: SearchDay, rhs: SearchDay) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }
}

/// A word or phrase to match.
public struct SearchTerm: Sendable, Hashable {
    public var text: String
    /// Typed in double quotes: matched as whole words, never as a prefix.
    public var isQuoted: Bool

    public init(_ text: String, isQuoted: Bool = false) {
        self.text = text
        self.isQuoted = isQuoted
    }
}

/// A search split into free text and filters. Built by `SearchQueryParser`.
public struct ParsedSearchQuery: Sendable, Hashable {
    /// Matched against every indexed field.
    public var terms: [SearchTerm] = []
    /// Matched against sender names and addresses.
    public var from: [SearchTerm] = []
    /// Matched against To and Cc names and addresses.
    public var to: [SearchTerm] = []
    public var subject: [SearchTerm] = []
    public var hasAttachment = false
    public var isUnread = false
    public var isFlagged = false
    /// Messages dated before the start of this day.
    public var before: SearchDay?
    /// Messages dated on this day or later.
    public var after: SearchDay?

    public init() {}

    /// Nothing to search for or filter by.
    public var isEmpty: Bool {
        terms.isEmpty && from.isEmpty && to.isEmpty && subject.isEmpty
            && !hasAttachment && !isUnread && !isFlagged && before == nil && after == nil
    }

    /// The words to highlight in a matching subject or preview.
    public var highlightTerms: [String] {
        (terms + subject + from + to).map(\.text)
    }
}

/// Splits a search string into free text and operators. Pure; never fails. An operator with
/// a missing or unusable value (`from:` alone, `is:something`, `before:2026-13-40`) is
/// dropped, so a half-typed operator never turns into text that finds nothing.
public enum SearchQueryParser {
    public static func parse(_ text: String) -> ParsedSearchQuery {
        var query = ParsedSearchQuery()
        for token in tokens(text) {
            guard let key = token.key else {
                query.terms.append(SearchTerm(token.value, isQuoted: token.isQuoted))
                continue
            }
            let value = token.value
            let term = SearchTerm(value, isQuoted: token.isQuoted)
            let hasValue = !value.trimmingCharacters(in: .whitespaces).isEmpty
            switch key {
            case "from": if hasValue { query.from.append(term) }
            case "to": if hasValue { query.to.append(term) }
            case "subject": if hasValue { query.subject.append(term) }
            case "has":
                if ["attachment", "attachments"].contains(value.lowercased()) { query.hasAttachment = true }
            case "is":
                switch value.lowercased() {
                case "unread": query.isUnread = true
                case "flagged": query.isFlagged = true
                default: break
                }
            case "before":
                if let day = day(value) { query.before = day }
            case "after":
                if let day = day(value) { query.after = day }
            default:
                break
            }
        }
        return query
    }

    static let operators: Set<String> = ["from", "to", "subject", "has", "is", "before", "after"]

    struct Token: Equatable {
        /// The lowercased operator name, or nil for free text.
        var key: String?
        var value: String
        var isQuoted: Bool
    }

    /// Whitespace separates tokens except inside double quotes. A token `key:value` with a
    /// known key is an operator; anything else (`re:`, a URL) is free text. Quote characters
    /// are removed; an unclosed quote runs to the end.
    static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isWhitespace {
                index = text.index(after: index)
                continue
            }
            var raw = ""
            var inQuotes = false
            var quoteStart: Int?
            while index < text.endIndex {
                let character = text[index]
                if character == "\"" {
                    if !inQuotes, quoteStart == nil { quoteStart = raw.count }
                    inQuotes.toggle()
                } else if character.isWhitespace && !inQuotes {
                    break
                } else {
                    raw.append(character)
                }
                index = text.index(after: index)
            }
            if let colon = raw.firstIndex(of: ":"), raw[..<colon].count > 0 {
                let key = raw[..<colon].lowercased()
                let keyLength = raw.distance(from: raw.startIndex, to: colon)
                // A quote before the colon makes the whole token text (`"from:x"`).
                if operators.contains(key), (quoteStart ?? .max) > keyLength {
                    let value = String(raw[raw.index(after: colon)...])
                    result.append(Token(key: key, value: value, isQuoted: quoteStart == keyLength + 1))
                    continue
                }
            }
            if !raw.isEmpty {
                result.append(Token(key: nil, value: raw, isQuoted: quoteStart == 0))
            }
        }
        return result
    }

    /// `YYYY-MM-DD` or `YYYY/MM/DD`, a real calendar day.
    static func day(_ value: String) -> SearchDay? {
        let parts = value.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "/" }
        guard parts.count == 3, parts[0].count == 4, (1...2).contains(parts[1].count), (1...2).contains(parts[2].count),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let components = DateComponents(calendar: calendar, year: year, month: month, day: day)
        guard components.isValidDate else { return nil }
        return SearchDay(year: year, month: month, day: day)
    }
}

/// Where search terms appear in a subject or preview, for highlighting.
public enum SearchHighlighter {
    /// Ranges of `text` where a word starts with a word of one of `terms`, ignoring case and
    /// diacritics (so "mul" marks the start of "Müller"). Ascending, overlaps merged.
    public static func ranges(in text: String, terms: [String]) -> [Range<String.Index>] {
        let words = Set(terms.flatMap(Self.words)).sorted { $0.count > $1.count }
        guard !words.isEmpty, !text.isEmpty else { return [] }
        var found: [Range<String.Index>] = []
        for word in words {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(
                      of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                      range: searchStart..<text.endIndex)
            {
                if range.lowerBound == text.startIndex || !isWordCharacter(text[text.index(before: range.lowerBound)]) {
                    found.append(range)
                }
                searchStart = text.index(after: range.lowerBound)
            }
        }
        var merged: [Range<String.Index>] = []
        for range in found.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// The letter-and-digit runs of a term, as the search index splits text into words.
    static func words(_ term: String) -> [String] {
        term.split { !isWordCharacter($0) }.map(String.init)
    }

    static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}
