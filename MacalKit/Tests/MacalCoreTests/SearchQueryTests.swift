import Foundation
import Testing
@testable import MacalCore

struct SearchQueryParserTests {
    @Test func freeTextWordsAndPhrases() {
        let query = SearchQueryParser.parse("  invoice  \"next week\" Mül ")
        #expect(query.terms == [
            SearchTerm("invoice"), SearchTerm("next week", isQuoted: true), SearchTerm("Mül"),
        ])
        #expect(!query.isEmpty)
        #expect(SearchQueryParser.parse("   ").isEmpty)
        #expect(SearchQueryParser.parse("").isEmpty)
    }

    @Test func operatorsBecomeFilters() {
        let query = SearchQueryParser.parse(
            "From:anna to:\"Bob Smith\" subject:report has:attachment is:unread IS:Flagged before:2026-12-01 after:2026/11/02 budget")
        #expect(query.from == [SearchTerm("anna")])
        #expect(query.to == [SearchTerm("Bob Smith", isQuoted: true)])
        #expect(query.subject == [SearchTerm("report")])
        #expect(query.hasAttachment)
        #expect(query.isUnread)
        #expect(query.isFlagged)
        #expect(query.before == SearchDay(year: 2026, month: 12, day: 1))
        #expect(query.after == SearchDay(year: 2026, month: 11, day: 2))
        #expect(query.terms == [SearchTerm("budget")])
        #expect(query.highlightTerms == ["budget", "report", "anna", "Bob Smith"])
    }

    @Test func repeatedOperatorsAllApply() {
        let query = SearchQueryParser.parse("from:anna from:bob has:attachments")
        #expect(query.from.map(\.text) == ["anna", "bob"])
        #expect(query.hasAttachment)
    }

    @Test func halfTypedOrUnknownOperatorValuesAreDropped() {
        // While typing, an operator without a usable value filters nothing and adds no text.
        #expect(SearchQueryParser.parse("from:").isEmpty)
        #expect(SearchQueryParser.parse("is:unr").isEmpty)
        #expect(SearchQueryParser.parse("has:att").isEmpty)
        #expect(SearchQueryParser.parse("before:2026-1").isEmpty)
        #expect(SearchQueryParser.parse("after:2026-02-30").isEmpty)
        #expect(SearchQueryParser.parse("before:2026-13-01").isEmpty)
        #expect(SearchQueryParser.parse("from:\"\"").isEmpty)
        let partial = SearchQueryParser.parse("report is:")
        #expect(partial.terms == [SearchTerm("report")])
        #expect(!partial.isUnread)
    }

    @Test func unknownKeysAndQuotedOperatorsStayText() {
        let query = SearchQueryParser.parse("re:meeting https://example.com \"from:me\"")
        #expect(query.terms == [
            SearchTerm("re:meeting"), SearchTerm("https://example.com"), SearchTerm("from:me", isQuoted: true),
        ])
        #expect(query.from.isEmpty)
    }

    @Test func unclosedQuoteRunsToTheEnd() {
        let query = SearchQueryParser.parse("\"quarterly rep")
        #expect(query.terms == [SearchTerm("quarterly rep", isQuoted: true)])
        let value = SearchQueryParser.parse("from:\"Anna Mü")
        #expect(value.from == [SearchTerm("Anna Mü", isQuoted: true)])
    }

    @Test func quotesInsideAWordAreRemoved() {
        let query = SearchQueryParser.parse("say\"hello world\"")
        #expect(query.terms == [SearchTerm("sayhello world")])
    }

    @Test func searchDayStartsAtMidnightInTheCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let start = try #require(SearchDay(year: 2026, month: 12, day: 1).start(in: calendar))
        #expect(start == Date(timeIntervalSince1970: 1_796_079_600))
        #expect(SearchDay(year: 2026, month: 1, day: 31) < SearchDay(year: 2026, month: 2, day: 1))
    }
}

struct SearchHighlighterTests {
    private func marked(_ text: String, _ terms: [String]) -> [String] {
        SearchHighlighter.ranges(in: text, terms: terms).map { String(text[$0]) }
    }

    @Test func marksWordPrefixesIgnoringCaseAndDiacritics() {
        #expect(marked("Lunch with Anna Müller", ["mul"]) == ["Mül"])
        #expect(marked("Lunch with Anna Müller", ["MÜLLER", "anna"]) == ["Anna", "Müller"])
        #expect(marked("Invoice INV-2026 for invoices", ["inv"]) == ["Inv", "INV", "inv"])
    }

    @Test func ignoresMatchesInsideWords() {
        #expect(marked("Remuller and Muller", ["mul"]) == ["Mul"])
    }

    @Test func phrasesMarkEachWordAndOverlapsMerge() {
        #expect(marked("Bob Smith wrote", ["Bob Smith"]) == ["Bob", "Smith"])
        #expect(marked("Reporting", ["rep", "report"]) == ["Report"])
    }

    @Test func nothingToMark() {
        #expect(marked("Hello", []).isEmpty)
        #expect(marked("Hello", ["@"]).isEmpty)
        #expect(marked("", ["a"]).isEmpty)
    }
}
