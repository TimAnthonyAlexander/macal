import Foundation
import MacalCore
import Testing
@testable import MacalIMAP

@Suite struct ModifiedUTF7Tests {
    @Test func plainASCIIIsUnchanged() {
        #expect(ModifiedUTF7.decode("Sent Messages") == "Sent Messages")
        #expect(ModifiedUTF7.decode("[Gmail]/Sent Mail") == "[Gmail]/Sent Mail")
    }

    @Test func germanUmlaut() {
        #expect(ModifiedUTF7.decode("Entw&APw-rfe") == "Entwürfe")
        #expect(ModifiedUTF7.decode("Gel&APY-schte Elemente") == "Gelöschte Elemente")
    }

    @Test func ampersand() {
        #expect(ModifiedUTF7.decode("&-") == "&")
        #expect(ModifiedUTF7.decode("Tom &- Jerry") == "Tom & Jerry")
    }

    @Test func multiCharacterRuns() {
        // RFC 3501 example: "~peter/mail/台北/日本語".
        #expect(ModifiedUTF7.decode("~peter/mail/&U,BTFw-/&ZeVnLIqe-") == "~peter/mail/台北/日本語")
        // Two adjacent non-ASCII characters in one run.
        #expect(ModifiedUTF7.decode("&AOQA9gD8-") == "äöü")
        // Emoji (surrogate pair).
        #expect(ModifiedUTF7.decode("&2D3eAA-") == "😀")
    }

    @Test func malformedInputIsKept() {
        #expect(ModifiedUTF7.decode("A&B") == "A&B")
        #expect(ModifiedUTF7.decode("&!!!-") == "&!!!-")
    }
}

@Suite struct FolderRoleTests {
    private func roles(_ folders: [(String, [String])], delimiter: String? = "/") -> [String: FolderRole] {
        let candidates = folders.map { FolderCandidate(path: $0.0, delimiter: delimiter, attributes: $0.1) }
        return Dictionary(uniqueKeysWithValues: zip(folders.map(\.0), FolderRoleResolver.resolve(candidates)))
    }

    @Test func gmailSpecialUse() {
        let result = roles([
            ("INBOX", ["\\HasNoChildren"]),
            ("[Gmail]", ["\\HasChildren", "\\Noselect"]),
            ("[Gmail]/All Mail", ["\\All", "\\HasNoChildren"]),
            ("[Gmail]/Drafts", ["\\Drafts", "\\HasNoChildren"]),
            ("[Gmail]/Important", ["\\HasNoChildren", "\\Important"]),
            ("[Gmail]/Sent Mail", ["\\HasNoChildren", "\\Sent"]),
            ("[Gmail]/Spam", ["\\HasNoChildren", "\\Junk"]),
            ("[Gmail]/Starred", ["\\Flagged", "\\HasNoChildren"]),
            ("[Gmail]/Trash", ["\\HasNoChildren", "\\Trash"]),
            ("Sent", ["\\HasNoChildren"]),
        ])
        #expect(result["INBOX"] == .inbox)
        #expect(result["[Gmail]"] == FolderRole.none)
        #expect(result["[Gmail]/All Mail"] == .all)
        #expect(result["[Gmail]/Drafts"] == .drafts)
        #expect(result["[Gmail]/Important"] == .important)
        #expect(result["[Gmail]/Sent Mail"] == .sent)
        #expect(result["[Gmail]/Spam"] == .junk)
        #expect(result["[Gmail]/Starred"] == .flagged)
        #expect(result["[Gmail]/Trash"] == .trash)
        // A user label named "Sent" loses to the SPECIAL-USE folder.
        #expect(result["Sent"] == FolderRole.none)
    }

    @Test func nameFallbackWithCompetingNames() {
        // lima-city style: only \Junk marked, several Sent/Trash candidates, mUTF-7 names.
        let result = roles([
            ("INBOX", []),
            ("Sent", []),
            ("Sent Messages", []),
            ("Gesendet", []),
            ("Entw&APw-rfe", []),
            ("Trash", []),
            ("Deleted Messages", []),
            ("Papierkorb", []),
            ("Spam", []),
            ("Junk", ["\\Junk"]),
            ("Archiv", []),
            ("Projects/Archive", []),
        ])
        #expect(result["INBOX"] == .inbox)
        #expect(result["Sent"] == .sent)
        #expect(result["Sent Messages"] == FolderRole.none)
        #expect(result["Gesendet"] == FolderRole.none)
        #expect(result["Entw&APw-rfe"] == .drafts)
        #expect(result["Trash"] == .trash)
        #expect(result["Deleted Messages"] == FolderRole.none)
        #expect(result["Papierkorb"] == FolderRole.none)
        #expect(result["Junk"] == .junk)
        #expect(result["Spam"] == FolderRole.none)
        #expect(result["Archiv"] == .archive)
        #expect(result["Projects/Archive"] == FolderRole.none)
    }

    @Test func eachRoleGoesToExactlyOneFolder() {
        let result = roles([
            ("INBOX", []),
            ("Gesendete Objekte", []),
            ("Sent Items", []),
            ("Gelöschte Elemente", []),
            ("Deleted Items", []),
        ])
        let assigned = result.values.filter { $0 != .none }
        #expect(assigned.count == Set(assigned).count)
        #expect(result["Sent Items"] == .sent)
        #expect(result["Deleted Items"] == .trash)
    }

    @Test func courierStyleInboxChildren() {
        let result = roles([
            ("INBOX", []),
            ("INBOX.Sent", []),
            ("INBOX.Drafts", []),
            ("INBOX.Trash", []),
            ("INBOX.Spam", []),
            ("INBOX.Clients.Sent", []),
        ], delimiter: ".")
        #expect(result["INBOX.Sent"] == .sent)
        #expect(result["INBOX.Drafts"] == .drafts)
        #expect(result["INBOX.Trash"] == .trash)
        #expect(result["INBOX.Spam"] == .junk)
        #expect(result["INBOX.Clients.Sent"] == FolderRole.none)
    }

    @Test func caseInsensitiveNamesAndNonSelectable() {
        let result = roles([
            ("inbox", []),
            ("SENT", ["\\Noselect"]),
            ("sent messages", []),
            ("JUNK-E-MAIL", []),
        ])
        #expect(result["inbox"] == .inbox)
        #expect(result["SENT"] == FolderRole.none)
        #expect(result["sent messages"] == .sent)
        #expect(result["JUNK-E-MAIL"] == .junk)
    }

    @Test func specialUsePrefersConventionalName() {
        let result = roles([
            ("Old Sent", ["\\Sent"]),
            ("Sent", ["\\Sent"]),
        ])
        #expect(result["Sent"] == .sent)
        #expect(result["Old Sent"] == FolderRole.none)
    }

    @Test func displayNames() {
        #expect(FolderCandidate(path: "INBOX", delimiter: "/", attributes: []).displayName == "Inbox")
        #expect(FolderCandidate(path: "[Gmail]/Sent Mail", delimiter: "/", attributes: []).displayName == "Sent Mail")
        #expect(FolderCandidate(path: "INBOX.Entw&APw-rfe", delimiter: ".", attributes: []).displayName == "Entwürfe")
        #expect(FolderCandidate(path: "Flat", delimiter: nil, attributes: []).displayName == "Flat")
        #expect(!FolderCandidate(path: "[Gmail]", delimiter: "/", attributes: ["\\Noselect"]).isSelectable)
        #expect(!FolderCandidate(path: "Gone", delimiter: "/", attributes: ["\\NonExistent"]).isSelectable)
    }
}

@Suite struct RFC5322DateTests {
    private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    @Test func standardForm() {
        #expect(RFC5322Date.parse("Tue, 9 Dec 2025 14:03:22 +0100") == utc(2025, 12, 9, 13, 3, 22))
        #expect(RFC5322Date.parse("Tue, 09 Dec 2025 14:03:22 -0500") == utc(2025, 12, 9, 19, 3, 22))
    }

    @Test func withoutWeekdayOrSeconds() {
        #expect(RFC5322Date.parse("9 Dec 2025 14:03 +0000") == utc(2025, 12, 9, 14, 3, 0))
    }

    @Test func trailingCommentAndNamedZones() {
        #expect(RFC5322Date.parse("Tue, 9 Dec 2025 14:03:22 +0100 (CET)") == utc(2025, 12, 9, 13, 3, 22))
        #expect(RFC5322Date.parse("Tue, 9 Dec 2025 14:03:22 GMT") == utc(2025, 12, 9, 14, 3, 22))
        #expect(RFC5322Date.parse("Tue, 9 Dec 2025 14:03:22 EST") == utc(2025, 12, 9, 19, 3, 22))
        #expect(RFC5322Date.parse("Tue, 9 Dec 2025 14:03:22 CEST") == utc(2025, 12, 9, 12, 3, 22))
    }

    @Test func twoDigitYears() {
        #expect(RFC5322Date.parse("Mon, 1 Jan 24 00:00:00 +0000") == utc(2024, 1, 1, 0, 0, 0))
        #expect(RFC5322Date.parse("Fri, 31 Dec 99 23:59:59 +0000") == utc(1999, 12, 31, 23, 59, 59))
    }

    @Test func oddSpacingAndForms() {
        #expect(RFC5322Date.parse("  Tue,  9   Dec 2025   14:03:22   +0100 ") == utc(2025, 12, 9, 13, 3, 22))
        #expect(RFC5322Date.parse("Tue,9 Dec 2025 14:03:22 +0100") == utc(2025, 12, 9, 13, 3, 22))
        #expect(RFC5322Date.parse("9-Dec-2025 14:03:22 +0100") == utc(2025, 12, 9, 13, 3, 22))
        #expect(RFC5322Date.parse("Tue Dec  9 14:03:22 2025") == utc(2025, 12, 9, 14, 3, 22))
        #expect(RFC5322Date.parse("Tue, 9 December 2025 14:03:22 +01:00") == utc(2025, 12, 9, 13, 3, 22))
        #expect(RFC5322Date.parse("Tue, 9 Dec 2025 14:03:22") == utc(2025, 12, 9, 14, 3, 22))
    }

    @Test func iso8601Fallback() {
        #expect(RFC5322Date.parse("2025-12-09T14:03:22Z") == utc(2025, 12, 9, 14, 3, 22))
    }

    @Test func garbage() {
        #expect(RFC5322Date.parse("") == nil)
        #expect(RFC5322Date.parse("not a date") == nil)
        #expect(RFC5322Date.parse("Tue, 31 Feb 2025 10:00:00 +0000") == nil)
    }
}

@Suite struct XOAuth2Tests {
    @Test func initialResponse() {
        let raw = XOAuth2.initialResponse(username: "someone@example.com", accessToken: "ya29.token")
        #expect(raw == "user=someone@example.com\u{1}auth=Bearer ya29.token\u{1}\u{1}")
    }

    @Test func base64MatchesKnownValue() {
        // Example from Google's XOAUTH2 documentation.
        let encoded = XOAuth2.base64InitialResponse(
            username: "someuser@example.com",
            accessToken: "ya29.vF9dft4qmTc2Nvb3RlckBhdHRhdmlzdGEuY29tCg"
        )
        #expect(encoded == "dXNlcj1zb21ldXNlckBleGFtcGxlLmNvbQFhdXRoPUJlYXJlciB5YTI5LnZGOWRmdDRxbVRjMk52YjNSbGNrQmhkSFJoZG1semRHRXVZMjl0Q2cBAQ==")
    }
}

@Suite struct UIDRangeTests {
    @Test func collapsesContiguousUIDs() {
        #expect(IMAPConnection.ranges(from: [1, 2, 3, 7, 9, 10]) == [1...3, 7...7, 9...10])
        #expect(IMAPConnection.ranges(from: []) == [])
        #expect(IMAPConnection.ranges(from: [UInt32.max - 1, UInt32.max]) == [(UInt32.max - 1)...UInt32.max])
    }
}
