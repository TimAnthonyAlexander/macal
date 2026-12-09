import Foundation

/// How often and how recently each palette item was run, by item id. Codable so the app
/// can keep it in UserDefaults.
public struct PaletteHistory: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var count: Int
        public var lastUsed: Date
    }

    /// The most entries kept; the least recently used are dropped first.
    public static let capacity = 200
    /// After this long, the recency part of the boost has halved.
    public static let halfLife: TimeInterval = 3 * 24 * 60 * 60
    /// Uses beyond this many add nothing more.
    static let maxCountedUses = 10
    static let countWeight = 1.5
    static let recencyWeight = 15.0

    public private(set) var entries: [String: Entry]

    public init(entries: [String: Entry] = [:]) {
        self.entries = entries
    }

    public mutating func record(_ id: String, at date: Date = .now) {
        var entry = entries[id] ?? Entry(count: 0, lastUsed: date)
        entry.count += 1
        entry.lastUsed = date
        entries[id] = entry
        if entries.count > Self.capacity {
            let dropped = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }
                .prefix(entries.count - Self.capacity)
            for (key, _) in dropped { entries[key] = nil }
        }
    }

    /// Extra score for an item: up to 15 for frequent use plus up to 15 for recent use,
    /// halving every three days. It reorders close matches; a clearly better match still
    /// wins over a frequently used item that matches only scattered letters.
    public func boost(for id: String, now: Date = .now) -> Double {
        guard let entry = entries[id] else { return 0 }
        let uses = Double(min(entry.count, Self.maxCountedUses)) * Self.countWeight
        let age = max(0, now.timeIntervalSince(entry.lastUsed))
        let recency = Self.recencyWeight * pow(0.5, age / Self.halfLife)
        return uses + recency
    }
}
