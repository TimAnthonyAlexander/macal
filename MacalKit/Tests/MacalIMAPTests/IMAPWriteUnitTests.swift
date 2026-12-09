import Foundation
import MacalCore
import Testing
@testable import MacalIMAP

@Suite struct ModifiedUTF7EncodingTests {
    @Test func encodesKnownNames() {
        #expect(ModifiedUTF7.encode("Sent Messages") == "Sent Messages")
        #expect(ModifiedUTF7.encode("Entwürfe") == "Entw&APw-rfe")
        #expect(ModifiedUTF7.encode("Gelöschte Elemente") == "Gel&APY-schte Elemente")
        #expect(ModifiedUTF7.encode("Tom & Jerry") == "Tom &- Jerry")
        #expect(ModifiedUTF7.encode("~peter/mail/台北/日本語") == "~peter/mail/&U,BTFw-/&ZeVnLIqe-")
        #expect(ModifiedUTF7.encode("äöü") == "&AOQA9gD8-")
        #expect(ModifiedUTF7.encode("😀") == "&2D3eAA-")
        #expect(ModifiedUTF7.encode("") == "")
    }

    @Test func roundTrips() {
        let names = [
            "INBOX", "[Gmail]/Sent Mail", "Entwürfe", "Tom & Jerry", "&", "&&", "a&b&c",
            "台北/日本語", "😀 Party 🎉", "Ünïcödé/Sub Folder", "Tab\there", "Ende ß",
            "Mixed ASCII and 中文 and more", "~/./..", "\u{7F}control",
        ]
        for name in names {
            let encoded = ModifiedUTF7.encode(name)
            #expect(encoded.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }, "\(name)")
            #expect(ModifiedUTF7.decode(encoded) == name, "\(name) -> \(encoded)")
            #expect(ModifiedUTF7.isEncoded(encoded), "\(encoded)")
            #expect(ModifiedUTF7.mailboxPath(encoded) == encoded)
            #expect(ModifiedUTF7.mailboxPath(name) == encoded)
        }
    }

    @Test func serverPathsPassThrough() {
        #expect(ModifiedUTF7.mailboxPath("Entw&APw-rfe") == "Entw&APw-rfe")
        #expect(ModifiedUTF7.mailboxPath("INBOX.Entw&APw-rfe") == "INBOX.Entw&APw-rfe")
        #expect(ModifiedUTF7.mailboxPath("Entwürfe") == "Entw&APw-rfe")
        // A bare & is not valid modified UTF-7, so the name is taken as human-readable.
        #expect(ModifiedUTF7.mailboxPath("Tom & Jerry") == "Tom &- Jerry")
    }
}

@Suite struct WriteEncodingTests {
    @Test func uidChunksSortDedupeAndSplit() throws {
        #expect(try IMAPConnection.uidChunks([7, 3, 1, 2, 3]) == [[1...3, 7...7]])
        #expect(try IMAPConnection.uidChunks([]) == [])
        let many = (1...1_200).map { UInt32($0 * 2) }
        let chunks = try IMAPConnection.uidChunks(many)
        #expect(chunks.count == 3)
        #expect(chunks.map { $0.count } == [500, 500, 200])
        #expect(chunks.flatMap { $0 }.map(\.lowerBound) == many)
        #expect(throws: IMAPError.self) { try IMAPConnection.uidChunks([0, 5]) }
    }

    @Test func flagList() {
        #expect(IMAPConnection.flagList([.seen, .flagged]).map { String($0) } == ["\\Seen", "\\Flagged"])
        #expect(IMAPConnection.flagList([.answered, .deleted, .draft]).map { String($0) } == ["\\Answered", "\\Deleted", "\\Draft"])
        #expect(IMAPConnection.flagList([]).isEmpty)
    }

    @Test func internalDate() {
        let date = Date(timeIntervalSince1970: 1_765_288_800)  // 2025-12-09 14:00:00 UTC
        #expect(IMAPConnection.internalDateString(date, timeZone: TimeZone(identifier: "UTC")!) == "09-Dec-2025 14:00:00 +0000")
        #expect(IMAPConnection.internalDateString(date, timeZone: TimeZone(identifier: "Europe/Berlin")!) == "09-Dec-2025 15:00:00 +0100")
    }

    @Test func appendRejectsNonMessages() {
        #expect(throws: IMAPError.self) {
            try IMAPConnection.appendCommand(Data(), to: "INBOX", flags: [], date: nil)
        }
        #expect(throws: IMAPError.self) {
            try IMAPConnection.appendCommand(Data("hello".utf8), to: "INBOX", flags: [], date: nil)
        }
    }
}

/// Write commands against a scripted local server: what goes on the wire.
@Suite(.serialized) struct FakeServerWriteTests {
    static let fullCaps = "IMAP4rev1 IDLE MOVE UIDPLUS LITERAL+ UNSELECT"

    private func withServer(
        _ behavior: FakeIMAPServer.Behavior,
        allowsWrites: Bool = true,
        _ body: (FakeIMAPServer, IMAPConnection) async throws -> Void
    ) async throws {
        let server = try await FakeIMAPServer.start(behavior)
        let connection = try await server.connect(allowsWrites: allowsWrites)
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

    @Test func storeAddAndRemove() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.store(.add([.seen, .flagged]), uids: [7, 1, 2, 3, 3], in: "INBOX")
            try await connection.store(.remove(.seen), uids: [9], in: "INBOX")
            try await connection.store(.add([]), uids: [9], in: "INBOX")
            try await connection.store(.add(.seen), uids: [], in: "INBOX")
            #expect(server.sessionCommands == [
                "SELECT \"INBOX\"",
                "UID STORE 1:3,7 +FLAGS.SILENT (\\Seen \\Flagged)",
                "UID STORE 9 -FLAGS.SILENT (\\Seen)",
            ])
        }
    }

    @Test func storeChunksLargeSets() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.store(.add(.seen), uids: (1...1_200).map { UInt32($0 * 2) }, in: "INBOX")
            let stores = server.sessionCommands.filter { $0.hasPrefix("UID STORE") }
            #expect(stores.count == 3)
            #expect(stores.first?.hasPrefix("UID STORE 2,4,6,") == true)
        }
    }

    @Test func moveUsesMoveWhenAdvertised() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.move(uids: [5, 6, 9], from: "INBOX", to: "Archiv")
            #expect(server.sessionCommands == ["SELECT \"INBOX\"", "UID MOVE 5:6,9 \"Archiv\""])
        }
    }

    @Test func moveFallsBackToCopyAndUIDExpunge() async throws {
        try await withServer(.init(capabilities: "IMAP4rev1 UIDPLUS")) { server, connection in
            try await connection.move(uids: [5, 9], from: "INBOX", to: "Entw&APw-rfe")
            #expect(server.sessionCommands == [
                "SELECT \"INBOX\"",
                "UID COPY 5,9 \"Entw&APw-rfe\"",
                "UID STORE 5,9 +FLAGS.SILENT (\\Deleted)",
                "UID EXPUNGE 5,9",
            ])
            #expect(!server.commands.contains("EXPUNGE"))
        }
    }

    @Test func failedCopyDeletesNothing() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: "IMAP4rev1 UIDPLUS") { command in
            command.hasPrefix("UID COPY") ? ["NO [TRYCREATE] no such folder"] : nil
        }
        try await withServer(behavior) { server, connection in
            await #expect(throws: IMAPError.self) {
                try await connection.move(uids: [5], from: "INBOX", to: "Missing")
            }
            #expect(!server.commands.contains { $0.contains("STORE") || $0.contains("EXPUNGE") })
        }
    }

    @Test func moveAndExpungeRefuseWithoutMoveOrUIDPlus() async throws {
        try await withServer(.init(capabilities: "IMAP4rev1")) { server, connection in
            await #expect(throws: IMAPError.self) {
                try await connection.move(uids: [5], from: "INBOX", to: "Archive")
            }
            await #expect(throws: IMAPError.self) {
                try await connection.expunge(uids: [5], in: "INBOX")
            }
            #expect(server.sessionCommands.isEmpty)
        }
    }

    @Test func expungeOnlyTheGivenUIDs() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.expunge(uids: [4, 2], in: "Trash")
            #expect(server.sessionCommands == [
                "SELECT \"Trash\"",
                "UID STORE 2,4 +FLAGS.SILENT (\\Deleted)",
                "UID EXPUNGE 2,4",
            ])
        }
    }

    @Test func appendWithLiteralPlus() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.fullCaps) { command in
            command.hasPrefix("APPEND") ? ["OK [APPENDUID 7 42] done"] : nil
        }
        let message = Data("Subject: Hi\r\nMessage-ID: <x@y>\r\n\r\nHello.\r\n".utf8)
        try await withServer(behavior) { server, connection in
            let date = Date(timeIntervalSince1970: 1_765_288_800)
            let uid = try await connection.append(message, to: "Drafts", flags: [.seen, .draft], date: date)
            #expect(uid == 42)
            let append = try #require(server.received.first { $0.command.hasPrefix("APPEND") })
            let dateText = IMAPConnection.internalDateString(date)
            #expect(append.command == "APPEND \"Drafts\" (\\Seen \\Draft) \"\(dateText)\" {\(message.count)+}")
            #expect(append.literals == [message])
        }
    }

    @Test func appendWithSynchronizingLiteral() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: "IMAP4rev1 UIDPLUS") { command in
            command.hasPrefix("APPEND") ? ["OK done"] : nil
        }
        let message = Data(("Subject: Big\r\n\r\n" + String(repeating: "x", count: 6_000) + "\r\n").utf8)
        try await withServer(behavior) { server, connection in
            let uid = try await connection.append(message, to: "INBOX", flags: [], date: nil)
            #expect(uid == nil)
            let append = try #require(server.received.first { $0.command.hasPrefix("APPEND") })
            #expect(append.command == "APPEND \"INBOX\" {\(message.count)}")
            #expect(append.literals == [message])
            // The session keeps working after the literal exchange.
            _ = try await connection.status(of: "INBOX")
        }
    }

    @Test func createAndDeleteEncodeNames() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.createFolder("Entwürfe")
            try await connection.createFolder("Projekte/Tom & Jerry")
            try await connection.deleteFolder("Entw&APw-rfe")
            await #expect(throws: IMAPError.self) { try await connection.deleteFolder("INBOX") }
            #expect(server.sessionCommands == [
                "CREATE \"Entw&APw-rfe\"",
                "CREATE \"Projekte/Tom &- Jerry\"",
                "DELETE \"Entw&APw-rfe\"",
            ])
        }
    }

    @Test func deletingTheOpenFolderUnselectsFirst() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.store(.add(.seen), uids: [1], in: "Old")
            try await connection.deleteFolder("Old")
            #expect(server.sessionCommands == ["SELECT \"Old\"", "UID STORE 1 +FLAGS.SILENT (\\Seen)", "UNSELECT", "DELETE \"Old\""])
        }
    }

    @Test func readsAfterWritesReExamine() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            try await connection.store(.add(.seen), uids: [1], in: "INBOX")
            _ = try await connection.fetchSummaries(in: "INBOX", uids: 1...5)
            try await connection.store(.add(.flagged), uids: [1], in: "INBOX")
            try await connection.store(.add(.seen), uids: [2], in: "INBOX")
            let opens = server.sessionCommands.filter { $0.hasPrefix("SELECT") || $0.hasPrefix("EXAMINE") }
            #expect(opens == ["SELECT \"INBOX\"", "EXAMINE \"INBOX\"", "SELECT \"INBOX\""])
        }
    }

    @Test func idleReturnsOnExists() async throws {
        var behavior = FakeIMAPServer.Behavior(capabilities: Self.fullCaps)
        behavior.idlePush = ["* 4 EXISTS"]
        try await withServer(behavior) { server, connection in
            let start = ContinuousClock.now
            let changed = try await connection.idle(in: "INBOX", timeout: .seconds(10))
            #expect(changed)
            #expect(ContinuousClock.now - start < .seconds(5))
            #expect(server.sessionCommands == ["EXAMINE \"INBOX\"", "IDLE", "DONE"])
            // The session is usable afterwards.
            _ = try await connection.status(of: "INBOX")
        }
    }

    @Test func idleTimesOutWithoutChanges() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            let start = ContinuousClock.now
            let changed = try await connection.idle(in: "INBOX", timeout: .milliseconds(500))
            #expect(!changed)
            #expect(ContinuousClock.now - start >= .milliseconds(450))
            #expect(server.sessionCommands.suffix(2) == ["IDLE", "DONE"])
        }
    }

    @Test func otherCallsEndIdleEarly() async throws {
        try await withServer(.init(capabilities: Self.fullCaps)) { server, connection in
            let start = ContinuousClock.now
            async let idled = connection.idle(in: "INBOX", timeout: .seconds(60))
            try await Task.sleep(for: .milliseconds(300))
            let status = try await connection.status(of: "INBOX")
            _ = status
            let changed = try await idled
            #expect(!changed)
            #expect(ContinuousClock.now - start < .seconds(10))
            #expect(server.sessionCommands.contains("DONE"))
        }
    }

    @Test func idleFallsBackToNOOP() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: "IMAP4rev1 UIDPLUS") { command in
            command == "NOOP" ? ["* 5 EXISTS", "OK done"] : nil
        }
        try await withServer(behavior) { server, connection in
            let changed = try await connection.idle(in: "INBOX", timeout: .seconds(5))
            #expect(changed)
            #expect(!server.commands.contains("IDLE"))
            #expect(server.sessionCommands.last == "NOOP")
        }
    }

    @Test func readOnlyConnectionRefusesWrites() async throws {
        try await withServer(.init(capabilities: Self.fullCaps), allowsWrites: false) { server, connection in
            let session: any IMAPSession = connection
            #expect((session as? any IMAPWriteSession) == nil)
            await #expect(throws: IMAPError.self) { try await connection.store(.add(.seen), uids: [1], in: "INBOX") }
            await #expect(throws: IMAPError.self) { try await connection.move(uids: [1], from: "INBOX", to: "X") }
            await #expect(throws: IMAPError.self) { try await connection.expunge(uids: [1], in: "INBOX") }
            await #expect(throws: IMAPError.self) {
                try await connection.append(Data("Subject: x\r\n\r\nbody\r\n".utf8), to: "INBOX", flags: [], date: nil)
            }
            await #expect(throws: IMAPError.self) { try await connection.createFolder("X") }
            await #expect(throws: IMAPError.self) { try await connection.deleteFolder("X") }
            await #expect(throws: IMAPError.self) { _ = try await connection.idle(in: "INBOX", timeout: .seconds(1)) }
            _ = try await connection.fetchSummaries(in: "INBOX", uids: 1...3)
            #expect(server.sessionCommands == ["EXAMINE \"INBOX\"", "UID FETCH 1:3 (UID FLAGS INTERNALDATE RFC822.SIZE ENVELOPE BODYSTRUCTURE)"])
        }
    }

    // MARK: - Draft operations

    @Test func appendReportingUIDReturnsValidityAndUID() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.fullCaps) { command in
            command.hasPrefix("APPEND") ? ["OK [APPENDUID 77 42] done"] : nil
        }
        try await withServer(behavior) { server, connection in
            let message = Data("Subject: Draft\r\nMessage-ID: <d@y>\r\n\r\nHello.\r\n".utf8)
            let result = try await connection.appendReportingUID(message, to: "Drafts", flags: [.draft, .seen], date: nil)
            #expect(result?.uidValidity == 77)
            #expect(result?.uid == 42)
            let uidPlus = await connection.supportsUIDPlus()
            #expect(uidPlus)
            #expect(server.sessionCommands == ["APPEND \"Drafts\" (\\Seen \\Draft) {\(message.count)+}"])
        }
    }

    @Test func appendReportingUIDWithoutAPPENDUID() async throws {
        try await withServer(.init(capabilities: "IMAP4rev1")) { _, connection in
            let message = Data("Subject: Draft\r\nMessage-ID: <d@y>\r\n\r\nHello.\r\n".utf8)
            let result = try await connection.appendReportingUID(message, to: "Drafts", flags: [.draft], date: nil)
            #expect(result == nil)
            let uidPlus = await connection.supportsUIDPlus()
            #expect(!uidPlus)
        }
    }

    @Test func messageIDSearchKeepsOnlyExactMatches() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.fullCaps) { command in
            if command.hasPrefix("UID SEARCH") { return ["* SEARCH 5 9 12", "OK done"] }
            if command.hasPrefix("UID FETCH") {
                return [
                    "* 1 FETCH (UID 5 ENVELOPE (NIL \"A\" NIL NIL NIL NIL NIL NIL NIL \"<draft-1@example.com>\"))",
                    "* 2 FETCH (UID 9 ENVELOPE (NIL \"B\" NIL NIL NIL NIL NIL NIL NIL \"<draft-1@example.com.other>\"))",
                    "* 3 FETCH (UID 12 ENVELOPE (NIL \"C\" NIL NIL NIL NIL NIL NIL NIL NIL))",
                    "OK done",
                ]
            }
            return nil
        }
        try await withServer(behavior) { server, connection in
            let uids = try await connection.uids(withMessageID: "draft-1@example.com", in: "Drafts")
            #expect(uids == [5])
            let validity = try await connection.uidValidity(of: "Drafts")
            #expect(validity == 7)
            // Each call opens the folder afresh, so it sees messages added since it was opened.
            #expect(server.sessionCommands == [
                "EXAMINE \"Drafts\"",
                "UID SEARCH HEADER \"Message-ID\" \"<draft-1@example.com>\"",
                "UID FETCH 5,9,12 (UID ENVELOPE)",
                "EXAMINE \"Drafts\"",
            ])
        }
    }

    @Test func messageIDSearchWithoutHitsFetchesNothing() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.fullCaps) { command in
            command.hasPrefix("UID SEARCH") ? ["* SEARCH", "OK done"] : nil
        }
        try await withServer(behavior) { server, connection in
            let uids = try await connection.uids(withMessageID: "<gone@example.com>", in: "Drafts")
            #expect(uids.isEmpty)
            #expect(!server.sessionCommands.contains { $0.hasPrefix("UID FETCH") })
            await #expect(throws: IMAPError.self) { try await connection.uids(withMessageID: "a\"b", in: "Drafts") }
        }
    }

    @Test func writeConnectionWrapsAWritableSession() async throws {
        let server = try await FakeIMAPServer.start(.init(capabilities: Self.fullCaps))
        let session: any IMAPWriteSession = IMAPWriteConnection(try await server.connect(allowsWrites: true))
        try await session.store(.add(.seen), uids: [3], in: "INBOX")
        await session.logout()
        await server.stop()
        #expect(server.sessionCommands == ["SELECT \"INBOX\"", "UID STORE 3 +FLAGS.SILENT (\\Seen)"])
    }
}
