import Foundation

/// Scores how well a typed query matches a title, Spotlight style: every query character
/// must appear in order, ignoring case and diacritics. Matches at word starts and runs of
/// consecutive characters score higher; skipped characters cost a little. Spaces in the
/// query are ignored, so "go fri" and "gofri" both match "Go to Friday".
public enum FuzzyMatcher {
    static let characterScore = 10
    static let wordStartBonus = 8
    static let consecutiveBonus = 6
    /// Cost per skipped character, capped per gap so long titles are not punished much.
    static let maxGapPenalty = 4
    static let prefixBonus = 12
    static let exactBonus = 20

    /// The score of the best way to match `query` in `candidate`, or nil if it does not match.
    /// An empty query matches everything with 0.
    public static func score(_ query: String, in candidate: String) -> Int? {
        let needle = Array(normalize(query).filter { !$0.isWhitespace })
        guard !needle.isEmpty else { return 0 }
        let normalizedCandidate = normalize(candidate)
        let haystack = Array(normalizedCandidate)
        let m = haystack.count
        guard needle.count <= m else { return nil }

        let wordStarts = (0..<m).map { isWordStart(haystack, at: $0) }
        func charScore(_ j: Int) -> Int { characterScore + (wordStarts[j] ? wordStartBonus : 0) }

        // scores[j]: the best score with the current query character matched at haystack[j].
        var scores = [Int?](repeating: nil, count: m)
        for j in 0..<m where haystack[j] == needle[0] {
            scores[j] = charScore(j) - min(j, maxGapPenalty)
        }
        for character in needle.dropFirst() {
            var next = [Int?](repeating: nil, count: m)
            // The best earlier match further back than the penalty cap, which costs the full cap.
            var farBest: Int?
            for j in 0..<m {
                let farIndex = j - maxGapPenalty - 2
                if farIndex >= 0, let far = scores[farIndex] {
                    farBest = max(farBest ?? .min, far)
                }
                guard haystack[j] == character, j > 0 else { continue }
                var best: Int?
                if let adjacent = scores[j - 1] {
                    best = adjacent + consecutiveBonus
                }
                // Matches 1...cap characters back skip that many characters.
                for skipped in 1...maxGapPenalty where j - 1 - skipped >= 0 {
                    if let earlier = scores[j - 1 - skipped] {
                        best = max(best ?? .min, earlier - skipped)
                    }
                }
                if let farBest {
                    best = max(best ?? .min, farBest - maxGapPenalty)
                }
                if let best { next[j] = best + charScore(j) }
            }
            scores = next
        }
        guard var result = scores.compactMap({ $0 }).max() else { return nil }

        let trimmedQuery = normalize(query).trimmingCharacters(in: .whitespaces)
        if String(haystack.filter { !$0.isWhitespace }) == String(needle) {
            result += exactBonus
        } else if normalizedCandidate.hasPrefix(trimmedQuery) {
            result += prefixBonus
        }
        return result
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func isWordStart(_ characters: [Character], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = characters[index - 1]
        return !(previous.isLetter || previous.isNumber)
    }
}
