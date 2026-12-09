import Foundation
import MacalCore
import Testing
@testable import MacalIMAP

/// UID SEARCH against the scripted local server: the commands sent and the UIDs read back.
@Suite(.serialized) struct FakeServerSearchTests {
    static let caps = "IMAP4rev1 IDLE UIDPLUS X-GM-EXT-1"

    private func withServer(
        _ behavior: FakeIMAPServer.Behavior,
        _ body: (FakeIMAPServer, IMAPConnection) async throws -> Void
    ) async throws {
        let server = try await FakeIMAPServer.start(behavior)
        let connection = try await server.connect(allowsWrites: false)
        do {
            try await body(server, connection)
        } catch {
            await connection.logout()
            await server.stop()
            throw error
        }
        await connection.logout()
        await server.stop()
    }

    private static let answer = FakeIMAPServer.Behavior(capabilities: caps) { command in
        guard command.hasPrefix("UID SEARCH") else { return nil }
        // Unsorted and with a duplicate: the result comes back sorted and unique.
        return ["* SEARCH 9 3 5 3", "OK done"]
    }

    @Test func textSearchExaminesAndANDsCriteria() async throws {
        try await withServer(Self.answer) { server, connection in
            let result = try await connection.searchUIDs(in: "INBOX", matching: [
                .text("budget"), .from("anna"), .to("bob"), .subject("q4 plan"), .unseen, .flagged,
                .before(SearchDay(year: 2026, month: 12, day: 1)), .since(SearchDay(year: 2026, month: 11, day: 2)),
            ])
            #expect(result.uidValidity == 7)
            #expect(result.uids == [3, 5, 9])
            #expect(server.sessionCommands == [
                "EXAMINE \"INBOX\"",
                #"UID SEARCH TEXT "budget" FROM "anna" (OR TO "bob" CC "bob") SUBJECT "q4 plan" UNSEEN FLAGGED BEFORE 1-Dec-2026 SINCE 2-Nov-2026"#,
            ])
        }
    }

    @Test func nonASCIIGoesAsUTF8() async throws {
        try await withServer(Self.answer) { server, connection in
            _ = try await connection.searchUIDs(in: "INBOX", matching: [.text("Müller")])
            let search = try #require(server.received.first { $0.command.hasPrefix("UID SEARCH") })
            #expect(search.command.hasPrefix("UID SEARCH CHARSET UTF-8 TEXT {"))
            #expect(search.literals == [Data("Müller".utf8)])
        }
    }

    @Test func gmailRawSearch() async throws {
        try await withServer(Self.answer) { server, connection in
            let result = try await connection.searchUIDs(
                in: "[Gmail]/All Mail", matching: [.gmailRaw(#"lisbon from:"TAP Air""#)])
            #expect(result.uids == [3, 5, 9])
            #expect(server.sessionCommands == [
                "EXAMINE \"[Gmail]/All Mail\"",
                #"UID SEARCH X-GM-RAW "lisbon from:\"TAP Air\"""#,
            ])
        }
    }

    @Test func noCriteriaSendsNoSearch() async throws {
        try await withServer(Self.answer) { server, connection in
            let result = try await connection.searchUIDs(in: "INBOX", matching: [])
            #expect(result.uids.isEmpty)
            #expect(!server.sessionCommands.contains { $0.hasPrefix("UID SEARCH") })
        }
    }

    @Test func refusedSearchThrowsCommandFailed() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            command.hasPrefix("UID SEARCH") ? ["NO [BADCHARSET] nope"] : nil
        }
        try await withServer(behavior) { _, connection in
            await #expect(throws: IMAPError.self) {
                _ = try await connection.searchUIDs(in: "INBOX", matching: [.text("x")])
            }
        }
    }
}
