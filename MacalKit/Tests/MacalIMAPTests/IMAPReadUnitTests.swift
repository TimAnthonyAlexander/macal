import Foundation
import MacalCore
import NIOCore
import Testing
@testable import MacalIMAP

/// Read commands against the scripted local server: FLAGS-only fetches and large literals.
@Suite(.serialized) struct FakeServerReadTests {
    static let caps = "IMAP4rev1 IDLE UIDPLUS"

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

    /// The UIDs of a sequence set such as `1:3,7,9:10`.
    private static func uids(inSet set: Substring) -> [UInt32] {
        set.split(separator: ",").flatMap { part -> [UInt32] in
            let bounds = part.split(separator: ":").compactMap { UInt32($0) }
            guard let first = bounds.first else { return [] }
            return Array(first...(bounds.last ?? first))
        }
    }

    // MARK: - fetchFlags

    @Test func fetchFlagsReturnsExactlyTheExistingUIDs() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH") else { return nil }
            return [
                "* 1 FETCH (UID 1 FLAGS (\\Seen))",
                "* 2 FETCH (UID 3 FLAGS ())",
                "* 3 FETCH (UID 5 FLAGS (\\Flagged \\Answered $Junk \\Recent))",
                // Unsolicited, outside the requested range.
                "* 9 FETCH (UID 99 FLAGS (\\Seen))",
                // Unsolicited, without FLAGS: must not wipe UID 1's flags.
                "* 1 FETCH (UID 1 RFC822.SIZE 10)",
                "OK done",
            ]
        }
        try await withServer(behavior) { server, connection in
            let flags = try await connection.fetchFlags(in: "INBOX", uids: 1...5)
            #expect(flags == [1: .seen, 3: [], 5: [.flagged, .answered]])
            #expect(server.sessionCommands == ["EXAMINE \"INBOX\"", "UID FETCH 1:5 (UID FLAGS)"])
        }
    }

    @Test func fetchFlagsPastUIDNextIsEmpty() async throws {
        try await withServer(.init(capabilities: Self.caps)) { server, connection in
            let flags = try await connection.fetchFlags(in: "INBOX", uids: 1_000...1_010)
            #expect(flags.isEmpty)
            // UID 0 is not a UID: a range made only of it sends nothing.
            #expect(try await connection.fetchFlags(in: "INBOX", uids: 0...0).isEmpty)
            #expect(server.sessionCommands == ["EXAMINE \"INBOX\"", "UID FETCH 1000:1010 (UID FLAGS)"])
        }
    }

    @Test func fetchFlagsSearchesAndChunksWideRanges() async throws {
        let existing = (1...1_200).map { UInt32($0 * 3) }
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            if command.hasPrefix("UID SEARCH") {
                return ["* SEARCH " + existing.map(String.init).joined(separator: " "), "OK done"]
            }
            guard command.hasPrefix("UID FETCH"), let set = command.split(separator: " ").dropFirst(2).first else {
                return nil
            }
            let lines = Self.uids(inSet: set).enumerated().map { index, uid in
                "* \(index + 1) FETCH (UID \(uid) FLAGS (\(uid % 2 == 0 ? "\\Seen" : "")))"
            }
            return lines + ["OK done"]
        }
        try await withServer(behavior) { server, connection in
            let flags = try await connection.fetchFlags(in: "INBOX", uids: 1...5_000)
            #expect(flags.count == 1_200)
            #expect(Set(flags.keys) == Set(existing))
            #expect(flags[6] == .seen)
            #expect(flags[9] == [])
            let commands = server.sessionCommands
            #expect(commands.first == "EXAMINE \"INBOX\"")
            #expect(commands.dropFirst().first == "UID SEARCH UID 1:5000")
            #expect(commands.filter { $0.hasPrefix("UID FETCH") }.count == 3)
            #expect(commands.filter { $0.hasPrefix("UID FETCH") }.allSatisfy { $0.hasSuffix("(UID FLAGS)") })
        }
    }

    // MARK: - searchUnseen and UID sets

    @Test func searchUnseenExaminesAndParsesAscending() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID SEARCH") else { return nil }
            return ["* SEARCH 42 7 1000 3", "OK done"]
        }
        try await withServer(behavior) { server, connection in
            let unseen = try await connection.searchUnseen(in: "Junk")
            #expect(unseen == [3, 7, 42, 1_000])
            #expect(server.sessionCommands == ["EXAMINE \"Junk\"", "UID SEARCH UNSEEN"])
        }
    }

    @Test func searchUnseenWithNoHitsIsEmpty() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID SEARCH") else { return nil }
            return ["* SEARCH", "OK done"]
        }
        try await withServer(behavior) { _, connection in
            let unseen = try await connection.searchUnseen(in: "INBOX")
            #expect(unseen.isEmpty)
        }
    }

    @Test func uidSetFetchesCollapseRunsAndKeepOnlyRequestedUIDs() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH"), let set = command.split(separator: " ").dropFirst(2).first else {
                return nil
            }
            // Unsolicited UID 50 must not come back.
            let lines = (Self.uids(inSet: set) + [50]).enumerated().map { index, uid in
                "* \(index + 1) FETCH (UID \(uid) FLAGS (\(uid == 7 ? "\\Seen" : "")))"
            }
            return lines + ["OK done"]
        }
        try await withServer(behavior) { server, connection in
            let flags = try await connection.fetchFlags(in: "INBOX", uidSet: [9, 1, 2, 3, 7, 0, 2])
            #expect(flags == [1: [], 2: [], 3: [], 7: .seen, 9: []])
            let summaries = try await connection.fetchSummaries(in: "INBOX", uidSet: [9, 3, 2])
            #expect(summaries.map(\.uid) == [2, 3, 9])
            #expect(summaries.allSatisfy { $0.uidValidity == 7 })
            #expect(try await connection.fetchSummaries(in: "INBOX", uidSet: [0]).isEmpty)
            #expect(server.sessionCommands == [
                "EXAMINE \"INBOX\"",
                "UID FETCH 1:3,7,9 (UID FLAGS)",
                "UID FETCH 2:3,9 (UID FLAGS INTERNALDATE RFC822.SIZE ENVELOPE BODYSTRUCTURE)",
            ])
        }
    }

    @Test func uidSetFetchesAreChunked() async throws {
        let wanted = (1...1_200).map { UInt32($0 * 3) }
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH"), let set = command.split(separator: " ").dropFirst(2).first else {
                return nil
            }
            let lines = Self.uids(inSet: set).enumerated().map { index, uid in "* \(index + 1) FETCH (UID \(uid) FLAGS ())" }
            return lines + ["OK done"]
        }
        try await withServer(behavior) { server, connection in
            let flags = try await connection.fetchFlags(in: "INBOX", uidSet: wanted)
            #expect(Set(flags.keys) == Set(wanted))
            let fetches = server.sessionCommands.filter { $0.hasPrefix("UID FETCH") }
            #expect(fetches.count == 3)
            #expect(!server.sessionCommands.contains { $0.hasPrefix("UID SEARCH") })
        }
    }

    // MARK: - Large literals

    /// A syntactically plain message of at least `size` bytes.
    private static func bigMessage(size: Int) -> String {
        var text = "From: a@example.test\r\nSubject: Big\r\n\r\n"
        let line = String(repeating: "x", count: 998) + "\r\n"
        while text.utf8.count < size { text += line }
        return text
    }

    @Test func rawMessageLargerThanFiveMiB() async throws {
        let message = Self.bigMessage(size: 6 << 20)
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH") else { return nil }
            return ["* 1 FETCH (UID 5 BODY[] {\(message.utf8.count)}\r\n\(message))", "OK done"]
        }
        try await withServer(behavior) { server, connection in
            let raw = try await connection.fetchRawMessage(in: "INBOX", uid: 5)
            #expect(raw.count == message.utf8.count)
            #expect(raw == Data(message.utf8))
            #expect(server.sessionCommands.last == "UID FETCH 5 (UID BODY.PEEK[])")
            // The connection is still in step with the server afterwards.
            let status = try await connection.status(of: "INBOX")
            #expect(status.uidNext == 10)
        }
    }

    @Test func streamedLiteralOverTheCommandLimitFailsBeforeBuffering() async throws {
        // A summary fetch never asks for a body; a server pushing 2 MiB of one is refused at
        // the literal header, without waiting for (or allocating) the bytes.
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH") else { return nil }
            return ["* 1 FETCH (UID 1 BODY[] {\(2 << 20)}"]
        }
        try await withServer(behavior) { _, connection in
            let start = ContinuousClock.now
            await #expect(throws: IMAPError.self) {
                _ = try await connection.fetchSummaries(in: "INBOX", uids: 1...3)
            }
            #expect(ContinuousClock.now - start < .seconds(3))
            await #expect(throws: IMAPError.sessionClosed) {
                _ = try await connection.status(of: "INBOX")
            }
        }
    }

    @Test func rawMessageOverTheMaximumIsRefused() async throws {
        let announced = IMAPConnection.maximumMessageSize + 1
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH") else { return nil }
            return ["* 1 FETCH (UID 5 BODY[] {\(announced)}"]
        }
        try await withServer(behavior) { _, connection in
            let start = ContinuousClock.now
            await #expect(throws: IMAPError.self) {
                _ = try await connection.fetchRawMessage(in: "INBOX", uid: 5)
            }
            #expect(ContinuousClock.now - start < .seconds(3))
        }
    }

    @Test func dataWithoutCopySharesAndKeepsTheBytes() {
        var buffer = ByteBufferAllocator().buffer(capacity: 16)
        buffer.writeString("hello world")
        buffer.moveReaderIndex(forwardBy: 6)
        var data: Data? = buffer.dataWithoutCopy()
        #expect(data == Data("world".utf8))
        // Writing to the buffer afterwards copies its storage; the Data keeps its bytes.
        buffer.writeString("!")
        buffer.setString("WORLD", at: 6)
        #expect(data == Data("world".utf8))
        data = nil
        #expect(ByteBuffer().dataWithoutCopy().isEmpty)
    }
}
