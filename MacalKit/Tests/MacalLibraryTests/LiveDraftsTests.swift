import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Testing
@testable import MacalLibrary

/// `DefaultMailOutbox.saveDraft` / `deleteDraft` against the real Gmail account. Run with
/// `MACAL_LIVE_TESTS=1`.
///
/// Data safety: the run creates one folder `Macal-Test-<UUID>`. The temporary store knows only
/// that folder, with the Drafts role injected, so the outbox cannot resolve the real Drafts
/// folder (or Trash: the Gmail Trash purge needs a Trash folder in the store and is skipped).
/// Every message the outbox touches is one this run APPENDed. Nothing is sent: SMTP and Graph
/// are `FakeSender`s. Cleanup expunges this run's messages from the test folder by exact UID
/// and deletes the folder, also when an assertion fails. Copies Gmail keeps in
/// [Gmail]/All Mail or moves to [Gmail]/Trash are left alone; the only access outside the test
/// folder is a read-only (EXAMINE) Message-ID search there, to report what Gmail did.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
struct LiveDraftsTests {
    let runID = UUID().uuidString
    var folder: String { "Macal-Test-\(runID)" }

    static var account: MailAccount { LiveActionsTests.account }

    private func connect() async throws -> any IMAPDraftSession {
        let session = try await NIOIMAPSessionFactory()
            .connectForWriting(account: Self.account, credential: .password(LiveActionsTests.password()))
        return try #require(session as? any IMAPDraftSession)
    }

    /// Stops the test before any write outside the folder this run created.
    private func checked(_ path: String) -> String {
        precondition(path == folder && path.hasPrefix("Macal-Test-"), "Refusing to write outside the test folder")
        return path
    }

    /// Every message in the test folder (all of them are this run's), read from the server.
    private func messages(session: any IMAPSession) async throws -> [MessageSummary] {
        let status = try await session.status(of: checked(folder))
        guard status.uidNext > 1 else { return [] }
        return try await session.fetchSummaries(in: folder, uids: 1...(status.uidNext - 1))
    }

    /// The folder's current content on a new read-only connection. A session that has the
    /// folder open keeps seeing Gmail's state from when it opened it.
    private func currentMessages() async throws -> [MessageSummary] {
        let reader = try await NIOIMAPSessionFactory().connect(account: Self.account, credential: .password(LiveActionsTests.password()))
        do {
            let result = try await messages(session: reader)
            await reader.logout()
            return result
        } catch {
            await reader.logout()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(5))) func saveReplaceAndDeleteInScratchFolder() async throws {
        let session = try await connect()
        var created: [String] = []
        var ours = Set<String>()
        do {
            try await session.createFolder(checked(folder))
            created.append(folder)
            try await run(session: session, ours: &ours)
        } catch {
            await cleanUp(session: session, created: created, ours: ours)
            throw error
        }
        await cleanUp(session: session, created: created, ours: ours)

        let reader = try await NIOIMAPSessionFactory().connect(account: Self.account, credential: .password(LiveActionsTests.password()))
        let left = try await reader.listFolders().filter { $0.path.contains(runID) }
        await reader.logout()
        #expect(left.isEmpty)
    }

    private func run(session: any IMAPDraftSession, ours: inout Set<String>) async throws {
        let account = Self.account
        try await withTemporaryStore { store in
            let accounts = InMemoryAccountRepository([account])
            let provider = DefaultCredentialProvider(
                store: InMemoryCredentialStore([account.id: .password(try LiveActionsTests.password())]))
            let library = GRDBMailLibrary(
                store: store, accounts: accounts,
                sessionPool: MailSessionPool(sessionFactory: NIOIMAPSessionFactory(), credentials: provider))
            let pool = MailWriteSessionPool(sessionFactory: NIOIMAPSessionFactory(), credentials: provider)
            let smtp = FakeSender()
            let graph = FakeSender()
            let outbox = DefaultMailOutbox(
                accounts: accounts, credentials: provider, store: store, library: library, writeSessions: pool,
                smtp: smtp, graph: graph, refresher: nil)
            let warnings = outbox.warnings.stream()

            // The store knows only the test folder, as the account's Drafts folder.
            try await store.replaceFolders(accountID: account.id, with: [
                MailFolder(accountID: account.id, path: checked(folder), displayName: folder, delimiter: "/",
                           role: .drafts, isSelectable: true),
            ])

            var draft = OutgoingMessage(
                from: account.fromAddress, to: [EmailAddress(name: "Macal Test", address: LiveSyncTests.username)],
                bcc: [EmailAddress(name: nil, address: "nobody@macal.invalid")],
                subject: "Macal live drafts test \(runID)", body: "First version. Safe to delete.")

            // Save.
            let first = try await outbox.saveDraft(draft, from: account.id, replacing: nil)
            ours.insert(first.messageID)
            #expect(first.folderPath == folder)
            #expect(first.uid != nil && first.uidValidity != nil)
            var inFolder = try await currentMessages()
            #expect(inFolder.map(\.messageID) == [first.messageID])
            #expect(inFolder.first?.uid == first.uid)
            #expect(inFolder.first?.flags.isSuperset(of: [.draft, .seen]) == true)

            // Replace: the old version goes (by UID), exactly one message remains.
            draft.body = "Second version. Safe to delete."
            let second = try await outbox.saveDraft(draft, from: account.id, replacing: first)
            ours.insert(second.messageID)
            inFolder = try await currentMessages()
            #expect(inFolder.map(\.messageID) == [second.messageID])

            // Replace through the Message-ID search path (no UID), so UID SEARCH HEADER runs on Gmail.
            draft.body = "Third version. Safe to delete."
            let secondWithoutUID = DraftHandle(
                accountID: account.id, folderPath: folder, uid: nil, uidValidity: nil, messageID: second.messageID)
            let third = try await outbox.saveDraft(draft, from: account.id, replacing: secondWithoutUID)
            ours.insert(third.messageID)
            inFolder = try await currentMessages()
            #expect(inFolder.map(\.messageID) == [third.messageID])

            // Delete: nothing remains.
            try await outbox.deleteDraft(third)
            #expect(try await currentMessages().isEmpty)

            // Deleting again finds nothing and changes nothing.
            try await outbox.deleteDraft(third)
            #expect(try await currentMessages().isEmpty)

            #expect(smtp.count == 0 && graph.count == 0)
            await pool.logoutAll()

            // No warnings were emitted.
            let warning = await withTaskGroup(of: MailOutboxWarning?.self) { group in
                group.addTask { var iterator = warnings.makeAsyncIterator(); return await iterator.next() }
                group.addTask { try? await Task.sleep(for: .milliseconds(200)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            #expect(warning == nil)
        }

        // Report (read-only) where Gmail put the removed drafts.
        for path in ["[Gmail]/Trash", "[Gmail]/All Mail"] {
            for id in ours.sorted() {
                let hits = (try? await session.uids(withMessageID: id, in: path)) ?? []
                print("Gmail after draft deletion: \(id) in \(path): \(hits.count) message(s)")
            }
        }
    }

    /// Expunges this run's messages from the test folder by exact UID, then deletes the folder.
    /// Never touches anything else. Retries once on a fresh connection.
    private func cleanUp(session: any IMAPDraftSession, created: [String], ours: Set<String>) async {
        guard !created.isEmpty else {
            await session.logout()
            return
        }
        var current = session
        for attempt in 0..<2 {
            do {
                let uids = try await messages(session: current)
                    .filter { $0.messageID.map(ours.contains) == true }.map(\.uid)
                if !uids.isEmpty { try await current.expunge(uids: uids, in: checked(folder)) }
                try await current.deleteFolder(checked(folder))
                await current.logout()
                return
            } catch {
                await current.logout()
                guard attempt == 0, let fresh = try? await connect() else {
                    Issue.record("Cleanup failed; delete \(folder) by hand: \(error)")
                    return
                }
                current = fresh
            }
        }
    }
}
