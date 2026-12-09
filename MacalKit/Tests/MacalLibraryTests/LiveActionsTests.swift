import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Testing
@testable import MacalLibrary

/// `DefaultMailActions` against the real Gmail account. Run with `MACAL_LIVE_TESTS=1`.
///
/// Data safety: the run creates two folders `Macal-Test-<UUID>` and `Macal-Test-<UUID>-b`,
/// APPENDs two messages whose Message-ID contains the run ID, and only ever acts on those.
/// The temporary store knows only the two test folders, so actions cannot resolve any other
/// folder, and `checked(_:)` stops the test before any write that names another folder or
/// message. Cleanup expunges this run's messages by exact UID and deletes both folders,
/// also when an assertion fails. Copies Gmail keeps in [Gmail]/All Mail are left alone.
/// Nothing is sent.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
struct LiveActionsTests {
    let runID = UUID().uuidString
    var folderA: String { "Macal-Test-\(runID)" }
    var folderB: String { "Macal-Test-\(runID)-b" }

    static let account = MailAccount(
        displayName: "Gmail live test", emailAddress: LiveSyncTests.username, username: LiveSyncTests.username,
        auth: .password,
        imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls)
    )

    static func password() throws -> String {
        try String(contentsOf: LiveSyncTests.passwordFile, encoding: .utf8).filter { !$0.isWhitespace }
    }

    private func connect() async throws -> any IMAPWriteSession {
        try await NIOIMAPSessionFactory().connectForWriting(account: Self.account, credential: .password(Self.password()))
    }

    /// Stops the test before any write outside the two folders this run created.
    private func checked(_ folder: String) -> String {
        precondition(folder == folderA || folder == folderB, "Refusing to write outside the test folders")
        precondition(folder.hasPrefix("Macal-Test-"))
        return folder
    }

    /// Stops the test before an action on a message this run did not APPEND.
    private func checked(_ messages: [MessageSummary]) -> [MessageSummary] {
        for message in messages {
            _ = checked(message.folderPath)
            precondition(message.accountID == Self.account.id)
            precondition(message.messageID?.contains(runID) == true, "Refusing to act on a message this run did not create")
        }
        return messages
    }

    private func messageID(_ number: Int) -> String { "macal-actions-test-\(runID)-\(number)@macal.invalid" }

    private func message(_ number: Int) -> Data {
        Data("""
            From: Macal Test <\(LiveSyncTests.username)>\r
            To: Macal Test <\(LiveSyncTests.username)>\r
            Subject: Macal live actions test \(runID) #\(number)\r
            Date: Tue, 9 Dec 2025 14:00:00 +0000\r
            Message-ID: <\(messageID(number))>\r
            MIME-Version: 1.0\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            Test message \(number) of a Macal actions live test. Safe to delete.\r

            """.utf8)
    }

    /// This run's messages in a test folder, by number, read from the server.
    private func ours(in folder: String, session: any IMAPWriteSession) async throws -> [Int: MessageSummary] {
        let status = try await session.status(of: checked(folder))
        guard status.uidNext > 1 else { return [:] }
        var result: [Int: MessageSummary] = [:]
        for summary in try await session.fetchSummaries(in: folder, uids: 1...(status.uidNext - 1)) {
            for number in 1...2 where summary.messageID == messageID(number) {
                result[number] = summary
            }
        }
        return result
    }

    @Test(.timeLimit(.minutes(5))) func actionsInScratchFolders() async throws {
        let session = try await connect()
        var created: [String] = []
        do {
            try await session.createFolder(checked(folderA))
            created.append(folderA)
            try await session.createFolder(checked(folderB))
            created.append(folderB)
            try await session.append(message(1), to: checked(folderA), flags: [], date: nil)
            try await session.append(message(2), to: checked(folderA), flags: [], date: nil)
            try await run(session: session)
        } catch {
            await cleanUp(session: session, created: created)
            throw error
        }
        await cleanUp(session: session, created: created)

        // Both test folders are gone (checked on a read-only session).
        let reader = try await NIOIMAPSessionFactory().connect(account: Self.account, credential: .password(Self.password()))
        let left = try await reader.listFolders().filter { $0.path.contains(runID) }
        await reader.logout()
        #expect(left.isEmpty)
    }

    private func run(session: any IMAPWriteSession) async throws {
        let account = Self.account
        try await withTemporaryStore { store in
            let accounts = InMemoryAccountRepository([account])
            let provider = DefaultCredentialProvider(store: InMemoryCredentialStore([account.id: .password(try Self.password())]))
            let engine = DefaultMailSyncEngine(
                accounts: accounts, credentials: provider, sessionFactory: NIOIMAPSessionFactory(), store: store)
            let pool = MailWriteSessionPool(sessionFactory: NIOIMAPSessionFactory(), credentials: provider)
            let actions = DefaultMailActions(store: store, accounts: accounts, writeSessions: pool, refresher: engine)

            // The store knows only the two test folders.
            try await store.replaceFolders(accountID: account.id, with: [folderA, folderB].map { path in
                MailFolder(accountID: account.id, path: path, displayName: path, delimiter: "/", role: .none, isSelectable: true)
            })
            await engine.refreshFolders(accountID: account.id, paths: [folderA, folderB])

            let cached = try await store.messages(account.id, folderA)
            let first = try #require(cached.first { $0.messageID == messageID(1) })
            let second = try #require(cached.first { $0.messageID == messageID(2) })
            #expect(cached.count == 2)
            #expect(!first.flags.contains(.seen))
            #expect(actions.canPerform(.move(toFolderPath: folderB), on: second))
            #expect(!actions.canPerform(.archive, on: second))

            try await actions.perform(.markRead, on: checked([first]))
            try await actions.perform(.flag, on: checked([first, second]))
            try await actions.perform(.move(toFolderPath: checked(folderB)), on: checked([second]))

            // Server state, read on the setup session.
            let inA = try await ours(in: folderA, session: session)
            let inB = try await ours(in: folderB, session: session)
            #expect(inA[1]?.flags.isSuperset(of: [.seen, .flagged]) == true)
            #expect(inA[2] == nil)
            #expect(inB[2]?.flags.contains(.flagged) == true)
            #expect(inB[2]?.flags.contains(.seen) == false)

            // Local state, after syncing both folders again.
            await engine.refreshFolders(accountID: account.id, paths: [folderA, folderB])
            let localA = try await store.messages(account.id, folderA)
            let localB = try await store.messages(account.id, folderB)
            #expect(localA.map(\.messageID) == [messageID(1)])
            #expect(localA.first?.flags.isSuperset(of: [.seen, .flagged]) == true)
            #expect(localB.map(\.messageID) == [messageID(2)])

            await engine.stop()
            await pool.logoutAll()
        }
    }

    /// Expunges this run's messages from the test folders by exact UID, then deletes the
    /// folders. Never touches anything else. Retries once on a fresh connection.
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
