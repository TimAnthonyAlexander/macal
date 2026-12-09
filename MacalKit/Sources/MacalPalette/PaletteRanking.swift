import Foundation

/// Orders palette items by fuzzy match plus recent use.
public enum PaletteRanking {
    /// Matches on extra search terms (an account's address, a folder's path) count a little
    /// less than matches on the title.
    static let keywordPenalty = 4

    /// The items that match `query`, best first. Each item is matched on its title and its
    /// keywords; the best of those plus the history boost is its score. Equal scores keep
    /// the input order. An empty query keeps every item, the most used and recent first.
    public static func rank<Item>(
        _ items: [Item],
        query: String,
        history: PaletteHistory,
        now: Date = .now,
        id: (Item) -> String,
        title: (Item) -> String,
        keywords: (Item) -> [String] = { _ in [] }
    ) -> [Item] {
        var scored: [(item: Item, score: Double, index: Int)] = []
        for (index, item) in items.enumerated() {
            var best = FuzzyMatcher.score(query, in: title(item))
            for keyword in keywords(item) {
                if let score = FuzzyMatcher.score(query, in: keyword) {
                    best = max(best ?? .min, score - keywordPenalty)
                }
            }
            guard let best else { continue }
            scored.append((item, Double(best) + history.boost(for: id(item), now: now), index))
        }
        scored.sort { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.index < rhs.index
        }
        return scored.map(\.item)
    }
}
