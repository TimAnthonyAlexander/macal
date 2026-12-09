import Foundation
import Testing
@testable import MacalPalette

// MARK: Fuzzy matcher

@Test func fuzzyMatchRequiresCharactersInOrder() {
    #expect(FuzzyMatcher.score("arc", in: "Archive") != nil)
    #expect(FuzzyMatcher.score("mtt", in: "Move to Trash") != nil)
    #expect(FuzzyMatcher.score("cra", in: "Archive") == nil)
    #expect(FuzzyMatcher.score("archives", in: "Archive") == nil)
}

@Test func fuzzyMatchIgnoresCaseDiacriticsAndQuerySpaces() {
    #expect(FuzzyMatcher.score("ENTWURFE", in: "Entwürfe") != nil)
    #expect(FuzzyMatcher.score("go fri", in: "Go to Friday") != nil)
    #expect(FuzzyMatcher.score("go fri", in: "Go to Friday") == FuzzyMatcher.score("gofri", in: "Go to Friday"))
}

@Test func emptyQueryMatchesEverythingEqually() {
    #expect(FuzzyMatcher.score("", in: "Reply") == 0)
    #expect(FuzzyMatcher.score("  ", in: "Forward") == 0)
}

@Test func wordStartsBeatMidWordMatches() throws {
    // "mt" at the starts of "Move to" beats "mt" scattered inside one word.
    let initials = try #require(FuzzyMatcher.score("mt", in: "Move to Trash"))
    let inside = try #require(FuzzyMatcher.score("mt", in: "Formatting"))
    #expect(initials > inside)
}

@Test func consecutiveRunsBeatScatteredMatches() throws {
    let run = try #require(FuzzyMatcher.score("arch", in: "Archive"))
    let scattered = try #require(FuzzyMatcher.score("arch", in: "Mark as Read, Check"))
    #expect(run > scattered)
}

@Test func exactAndPrefixMatchesScoreHighest() throws {
    let exact = try #require(FuzzyMatcher.score("inbox", in: "Inbox"))
    let prefix = try #require(FuzzyMatcher.score("inbox", in: "Inbox Archive"))
    let later = try #require(FuzzyMatcher.score("inbox", in: "Go to Inbox"))
    #expect(exact > prefix)
    #expect(prefix > later)
}

@Test func matcherFindsTheBestAlignmentNotTheFirst() throws {
    // A greedy matcher would take the "r" of "Mark" and lose the run in "Read".
    let score = try #require(FuzzyMatcher.score("read", in: "Mark as Read"))
    let direct = try #require(FuzzyMatcher.score("read", in: "Xxxx xx Read"))
    #expect(score == direct)
}

// MARK: Ranking and history

private struct Item: Equatable {
    let id: String
    let title: String
    var keywords: [String] = []
}

private func rank(_ items: [Item], _ query: String, _ history: PaletteHistory = PaletteHistory(), now: Date = .now) -> [String] {
    PaletteRanking.rank(items, query: query, history: history, now: now, id: \.id, title: \.title, keywords: \.keywords)
        .map(\.id)
}

@Test func rankingDropsNonMatchesAndOrdersByScore() {
    let items = [
        Item(id: "trash", title: "Move to Trash"),
        Item(id: "reply", title: "Reply"),
        Item(id: "replyAll", title: "Reply All"),
    ]
    #expect(rank(items, "reply") == ["reply", "replyAll"])
    #expect(rank(items, "mtt") == ["trash"])
}

@Test func emptyQueryKeepsOrderWithoutHistory() {
    let items = [Item(id: "a", title: "Archive"), Item(id: "b", title: "Forward"), Item(id: "c", title: "Reply")]
    #expect(rank(items, "") == ["a", "b", "c"])
}

@Test func recentUseBreaksTiesAndLeadsEmptyQuery() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let items = [Item(id: "inbox", title: "Go to Inbox"), Item(id: "sent", title: "Go to Sent")]
    var history = PaletteHistory()
    history.record("sent", at: now.addingTimeInterval(-60))
    #expect(rank(items, "", history, now: now) == ["sent", "inbox"])
    #expect(rank(items, "go to", history, now: now) == ["sent", "inbox"])
}

@Test func recentUseLiftsACloseMatchButNotAPoorOne() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let items = [
        Item(id: "archive", title: "Archive"),
        Item(id: "parachute", title: "Parachute Diving Experience"),
        Item(id: "archiveAll", title: "Archive All"),
    ]
    var history = PaletteHistory()
    for _ in 0..<20 {
        history.record("parachute", at: now)
        history.record("archiveAll", at: now)
    }
    // A heavily used item that matches only scattered letters stays below an exact match;
    // a heavily used item that matches almost as well moves above it.
    #expect(rank(items, "archive", history, now: now) == ["archiveAll", "archive", "parachute"])
}

@Test func recentUseOutranksOlderUse() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let items = [Item(id: "work", title: "Go to Work"), Item(id: "home", title: "Go to Home")]
    var history = PaletteHistory()
    history.record("work", at: now.addingTimeInterval(-30 * 24 * 3600))
    history.record("home", at: now.addingTimeInterval(-3600))
    #expect(rank(items, "go to", history, now: now) == ["home", "work"])
}

@Test func keywordsMatchSlightlyBelowTitles() {
    let items = [
        Item(id: "folder", title: "Go to Work › Projects", keywords: ["tim@example.com"]),
        Item(id: "account", title: "Tim", keywords: []),
    ]
    #expect(rank(items, "tim") == ["account", "folder"])
    #expect(rank(items, "example") == ["folder"])
}

@Test func historyBoostDecaysAndCapsCount() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var history = PaletteHistory()
    history.record("a", at: now)
    let fresh = history.boost(for: "a", now: now)
    let later = history.boost(for: "a", now: now.addingTimeInterval(PaletteHistory.halfLife))
    #expect(fresh > later)
    #expect(history.boost(for: "unknown", now: now) == 0)

    var heavy = PaletteHistory()
    for _ in 0..<100 { heavy.record("a", at: now) }
    var capped = PaletteHistory()
    for _ in 0..<PaletteHistory.maxCountedUses { capped.record("a", at: now) }
    #expect(heavy.boost(for: "a", now: now) == capped.boost(for: "a", now: now))
}

@Test func historyDropsLeastRecentBeyondCapacity() {
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var history = PaletteHistory()
    for index in 0...PaletteHistory.capacity {
        history.record("item\(index)", at: start.addingTimeInterval(Double(index)))
    }
    #expect(history.entries.count == PaletteHistory.capacity)
    #expect(history.entries["item0"] == nil)
    #expect(history.entries["item\(PaletteHistory.capacity)"] != nil)
}

@Test func historyRoundTripsThroughJSON() throws {
    var history = PaletteHistory()
    history.record("inbox", at: Date(timeIntervalSinceReferenceDate: 800_000_000))
    let data = try JSONEncoder().encode(history)
    #expect(try JSONDecoder().decode(PaletteHistory.self, from: data) == history)
}

// MARK: Date queries

private var calendar: Calendar { .autoupdatingCurrent }

@Test func dateQueryReadsAnExplicitDate() throws {
    let day = try #require(PaletteDateQuery.day(in: "December 24, 2027", calendar: calendar))
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: day)
    #expect(parts.year == 2027 && parts.month == 12 && parts.day == 24)
    #expect(parts.hour == 0 && parts.minute == 0)
}

@Test func dateQueryReadsRelativeDays() throws {
    let tomorrow = try #require(PaletteDateQuery.day(in: "tomorrow", calendar: calendar))
    let expected = calendar.startOfDay(for: try #require(calendar.date(byAdding: .day, value: 1, to: .now)))
    #expect(tomorrow == expected)
}

@Test func dateQueryReadsNextWeekday() throws {
    let friday = try #require(PaletteDateQuery.day(in: "next Friday", calendar: calendar))
    #expect(calendar.component(.weekday, from: friday) == 6)
    let today = calendar.startOfDay(for: .now)
    #expect(friday > today)
    #expect(friday.timeIntervalSince(today) <= 15 * 24 * 3600)
}

@Test func dateQueryDropsGoTo() throws {
    let plain = try #require(PaletteDateQuery.day(in: "next friday", calendar: calendar))
    #expect(PaletteDateQuery.day(in: "Go to next Friday", calendar: calendar) == plain)
    #expect(PaletteDateQuery.day(in: "go to next friday.", calendar: calendar) == plain)
}

@Test func dateQueryIgnoresTextThatIsNotOnlyADate() {
    #expect(PaletteDateQuery.day(in: "Archive", calendar: calendar) == nil)
    #expect(PaletteDateQuery.day(in: "", calendar: calendar) == nil)
    #expect(PaletteDateQuery.day(in: "go to", calendar: calendar) == nil)
    #expect(PaletteDateQuery.day(in: "reply to Anna tomorrow", calendar: calendar) == nil)
}
