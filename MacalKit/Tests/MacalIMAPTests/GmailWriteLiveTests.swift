import Foundation
import MacalCore
import Testing
@testable import MacalIMAP

/// Write tests against the real Gmail account. Run with `MACAL_LIVE_TESTS=1`.
///
/// Data safety: every write goes through `checked(_:)`, which only lets through the two
/// `Macal-Test-<UUID>` folders this run creates. Messages touched are only the ones this run
/// APPENDs, identified by a Message-ID that contains the run ID. Cleanup expunges those
/// messages by exact UID and deletes both folders, also when an assertion fails. Messages that
/// Gmail keeps in [Gmail]/All Mail afterwards are left alone.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
struct GmailWriteLiveTests {
    let runID = UUID().uuidString
    var folderA: String { "Macal-Test-\(runID)" }
    var folderB: String { "Macal-Test-\(runID)-b" }

    private func connect() async throws -> any IMAPWriteSession {
        try await NIOIMAPSessionFactory().connectForWriting(
            account: GmailLiveTests.account,
            credential: .password(GmailLiveTests.password())
        )
    }

    /// Stops the test before any write that would touch a folder this run did not create.
    private func checked(_ folder: String) -> String {
        precondition(folder == folderA || folder == folderB, "Refusing to write outside the test folders")
        precondition(folder.hasPrefix("Macal-Test-"))
        return folder
    }

    private func messageID(_ number: Int) -> String { "macal-test-\(runID)-\(number)@macal.invalid" }

    private func message(_ number: Int, padding: Int = 0) -> Data {
        var text = """
        From: Macal Test <\(GmailLiveTests.username)>\r
        To: Macal Test <\(GmailLiveTests.username)>\r
        Subject: Macal live write test \(runID) #\(number)\r
        Date: Tue, 9 Dec 2025 14:00:00 +0000\r
        Message-ID: <\(messageID(number))>\r
        MIME-Version: 1.0\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Test message \(number) of a Macal IMAP live test. Safe to delete.\r

        """
        for _ in 0..<(padding / 64) {
            text += String(repeating: "x", count: 62) + "\r\n"
        }
        return Data(text.utf8)
    }

    /// Our messages in a test folder, by message number.
    private func ours(in folder: String, session: any IMAPWriteSession) async throws -> [Int: MessageSummary] {
        let status = try await session.status(of: checked(folder))
        guard status.uidNext > 1 else { return [:] }
        let summaries = try await session.fetchSummaries(in: folder, uids: 1...(status.uidNext - 1))
        var result: [Int: MessageSummary] = [:]
        for summary in summaries {
            for number in 1...3 where summary.messageID == messageID(number) {
                result[number] = summary
            }
        }
        return result
    }

    @Test func writeOperationsInScratchFolders() async throws {
        let session = try await connect()
        var created: [String] = []
        do {
            try await run(session: session, created: &created)
        } catch {
            await cleanUp(session: session, created: created)
            throw error
        }
        await cleanUp(session: session, created: created)

        // Both test folders are gone (checked on a read-only session).
        let reader = try await NIOIMAPSessionFactory().connect(
            account: GmailLiveTests.account,
            credential: .password(GmailLiveTests.password())
        )
        let left = try await reader.listFolders().filter { $0.path.contains(runID) }
        await reader.logout()
        #expect(left.isEmpty)
    }

    private func run(session: any IMAPWriteSession, created: inout [String]) async throws {
        try await session.createFolder(checked(folderA))
        created.append(folderA)
        try await session.createFolder(checked(folderB))
        created.append(folderB)
        let folders = try await session.listFolders()
        #expect(folders.contains { $0.path == folderA })
        #expect(folders.contains { $0.path == folderB })

        // APPEND: one small message (LITERAL- on Gmail) and one over 4096 bytes, which has to
        // wait for the server's continuation.
        let uid1 = try await session.append(message(1), to: checked(folderA), flags: [], date: Date())
        let uid2 = try await session.append(message(2, padding: 6_000), to: checked(folderA), flags: [.seen], date: nil)
        let first = try #require(uid1)
        let second = try #require(uid2)
        #expect(second > first)

        var inA = try await ours(in: folderA, session: session)
        #expect(inA[1]?.uid == first)
        #expect(inA[2]?.uid == second)
        #expect(inA[1]?.flags.contains(.seen) == false)
        #expect(inA[2]?.flags.contains(.seen) == true)

        // STORE: add, then remove, \Seen and \Flagged.
        try await session.store(.add([.seen, .flagged]), uids: [first, second], in: checked(folderA))
        inA = try await ours(in: folderA, session: session)
        #expect(inA[1]?.flags.isSuperset(of: [.seen, .flagged]) == true)
        #expect(inA[2]?.flags.isSuperset(of: [.seen, .flagged]) == true)

        try await session.store(.remove(.seen), uids: [first], in: checked(folderA))
        try await session.store(.remove(.flagged), uids: [second], in: checked(folderA))
        inA = try await ours(in: folderA, session: session)
        #expect(inA[1]?.flags.contains(.seen) == false)
        #expect(inA[1]?.flags.contains(.flagged) == true)
        #expect(inA[2]?.flags.contains(.seen) == true)
        #expect(inA[2]?.flags.contains(.flagged) == false)

        // MOVE message 1 to the second folder.
        try await session.move(uids: [first], from: checked(folderA), to: checked(folderB))
        inA = try await ours(in: folderA, session: session)
        let inB = try await ours(in: folderB, session: session)
        #expect(inA[1] == nil)
        #expect(inA[2]?.uid == second)
        #expect(inB[1] != nil)

        // EXPUNGE message 2.
        try await session.expunge(uids: [second], in: checked(folderA))
        inA = try await ours(in: folderA, session: session)
        #expect(inA.isEmpty)

        // IDLE on the first folder while another connection appends message 3 into it.
        let folder = checked(folderA)
        let third = message(3)
        let appender = Task {
            try await Task.sleep(for: .seconds(2))
            let other = try await connect()
            do {
                _ = try await other.append(third, to: folder, flags: [], date: nil)            } catch {
                await other.logout()
                throw error
            }
            await other.logout()
        }
        // Gmail pushes EXISTS for a label folder with a delay (about 26 s seen on 2026-12-09).
        let start = ContinuousClock.now
        let changed = try await session.idle(in: folder, timeout: .seconds(90))
        let waited = ContinuousClock.now - start
        try await appender.value
        #expect(changed)
        #expect(waited < .seconds(90))
        #expect(waited >= .seconds(1))

        inA = try await ours(in: folderA, session: session)
        #expect(inA[3] != nil)

        // A short IDLE with nothing happening returns false after its timeout.
        let quiet = try await session.idle(in: folder, timeout: .seconds(3))
        #expect(!quiet)
    }

    /// Expunges this run's messages from the test folders by exact UID, then deletes the
    /// folders. Never touches anything else. Retries on a fresh connection if needed.
    private func cleanUp(session: any IMAPWriteSession, created: [String]) async {
        var current = session
        var remaining = created
        for attempt in 0..<2 {
            do {
                while let folder = remaining.first {
                    let uids = try await ours(in: checked(folder), session: current).values.map(\.uid)
                    if !uids.isEmpty {
                        try await current.expunge(uids: uids, in: checked(folder))
                    }
                    try await current.deleteFolder(checked(folder))
                    remaining.removeFirst()
                }
                await current.logout()
                return
            } catch {
                await current.logout()
                guard attempt == 0, let fresh = try? await connect() else {
                    Issue.record("Cleanup failed; delete \(remaining) by hand: \(error)")
                    return
                }
                current = fresh
            }
        }
    }
}
