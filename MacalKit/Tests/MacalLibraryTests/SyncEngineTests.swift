import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Testing
@testable import MacalLibrary

/// True for `.idle` after at least one successful sync.
func isSynced(_ state: AccountSyncState?) -> Bool {
    if case .idle(let lastSync)? = state { lastSync != nil } else { false }
}

@Suite(.timeLimit(.minutes(1)))
struct SyncEngineTests {
    struct Harness {
        let store: MailStore
        let server: FakeIMAPServer
        let accounts: InMemoryAccountRepository
        let credentials: InMemoryCredentialStore
        let engine: DefaultMailSyncEngine

        func folder(_ account: MailAccount, _ path: String) async throws -> StoredFolder {
            try #require(await store.folder(accountID: account.id, path: path))
        }

        func uids(_ account: MailAccount, _ path: String) async throws -> [UInt32] {
            try await store.cachedUIDs(accountID: account.id, path: path, uidValidity: folder(account, path).uidValidity ?? 0, in: 1...UInt32.max)
        }

        func messages(_ account: MailAccount, _ path: String) async throws -> [MessageSummary] {
            try await store.dbPool.read { db in
                try MailStore.fetchMessages(db, accountID: account.id, path: path, limit: 10_000)
            }
        }

        func state(_ account: MailAccount) async -> AccountSyncState? {
            await firstValue(of: engine.states()) { _ in true }?[account.id]
        }
    }

    let gmail = makeAccount("gmail")
    let other = makeAccount("other")

    private func withHarness(
        accounts list: [MailAccount]? = nil, pageSize: Int = 200, _ body: (Harness) async throws -> Void
    ) async throws {
        try await withTemporaryStore { store in
            let accounts = list ?? [gmail]
            let server = FakeIMAPServer()
            let repository = InMemoryAccountRepository(accounts)
            let credentials = InMemoryCredentialStore(Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, .password("secret")) }))
            let engine = DefaultMailSyncEngine(
                accounts: repository, credentials: DefaultCredentialProvider(store: credentials),
                sessionFactory: server, store: store, pageSize: pageSize)
            try await body(Harness(store: store, server: server, accounts: repository, credentials: credentials, engine: engine))
            await engine.stop()
        }
    }

    @Test func firstSyncFetchesNewestPage() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addFolder(makeFolder(gmail.id, "Sparse"))
            h.server.addFolder(makeFolder(gmail.id, "Small", role: .sent))
            h.server.addFolder(makeFolder(gmail.id, "[Gmail]", selectable: false))
            h.server.addMessages(gmail.id, "INBOX", count: 500)
            h.server.addMessages(gmail.id, "Sparse", uids: (1...400).map { UInt32($0) * 37 })
            h.server.addMessages(gmail.id, "Small", count: 12)

            await h.engine.syncNow(accountID: gmail.id)

            let inbox = try await h.folder(gmail, "INBOX")
            #expect(try await h.uids(gmail, "INBOX") == Array(301...500))
            #expect(inbox.highestSyncedUID == 500)
            #expect(inbox.lowestSyncedUID == 301)
            #expect(inbox.uidNext == 501)
            #expect(inbox.unseenCount == 500)

            let sparse = try await h.uids(gmail, "Sparse")
            #expect(sparse == (201...400).map { UInt32($0) * 37 })
            #expect(try await h.folder(gmail, "Sparse").lowestSyncedUID == 201 * 37)

            #expect(try await h.uids(gmail, "Small").count == 12)
            #expect(try await h.folder(gmail, "Small").lowestSyncedUID == 1)

            #expect(try await h.folder(gmail, "[Gmail]").highestSyncedUID == nil)
            #expect(try await h.store.storedFolders(accountID: gmail.id).prefix(2).map(\.folder.path) == ["INBOX", "Small"])
            #expect(isSynced(await h.state(gmail)))
        }
    }

    @Test func incrementalSyncFetchesOnlyNewUIDs() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 10)
            await h.engine.syncNow(accountID: gmail.id)
            h.server.state.withLock { $0.fetchedRanges.removeAll() }

            h.server.addMessages(gmail.id, "INBOX", count: 3)
            await h.engine.syncNow(accountID: gmail.id)

            let uids = try await h.uids(gmail, "INBOX")
            let highest = try await h.folder(gmail, "INBOX").highestSyncedUID
            #expect(uids == Array(1...13))
            #expect(highest == 13)
            // Summaries only for the new UIDs; the cached window is re-checked with flags only.
            let ranges = h.server.state.withLock { $0.fetchedRanges.map(\.2) }
            #expect(ranges == [11...13])
            let flagRanges = h.server.state.withLock { $0.flagRanges.map(\.2) }
            #expect(flagRanges == [1...10])
            #expect(h.server.connectCount(gmail.id) == 1)
        }
    }

    @Test func unchangedFolderFetchesNoSummaries() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 10)
            await h.engine.syncNow(accountID: gmail.id)
            let before = try await h.messages(gmail, "INBOX")
            h.server.state.withLock { $0.fetchedRanges.removeAll() }

            await h.engine.syncNow(accountID: gmail.id)

            #expect(h.server.state.withLock { $0.fetchedRanges.isEmpty })
            #expect(try await h.messages(gmail, "INBOX") == before)
        }
    }

    @Test func flagRemovalIsApplied() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 3)
            h.server.setFlags(gmail.id, "INBOX", uid: 2, [.seen, .answered, .flagged])
            await h.engine.syncNow(accountID: gmail.id)
            #expect(try await h.messages(gmail, "INBOX").first { $0.uid == 2 }?.flags == [.seen, .answered, .flagged])

            h.server.setFlags(gmail.id, "INBOX", uid: 2, [.answered])
            h.server.setFlags(gmail.id, "INBOX", uid: 3, [.draft])
            await h.engine.syncNow(accountID: gmail.id)

            let messages = try await h.messages(gmail, "INBOX")
            #expect(messages.first { $0.uid == 1 }?.flags == [])
            #expect(messages.first { $0.uid == 2 }?.flags == [.answered])
            #expect(messages.first { $0.uid == 3 }?.flags == [.draft])
            // Everything else about the rows is untouched.
            #expect(messages.first { $0.uid == 2 }?.subject == "Message 2")
        }
    }

    @Test func missingRowInWindowIsRefetched() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 10)
            await h.engine.syncNow(accountID: gmail.id)
            let accountID = gmail.id.uuidString
            try await h.store.dbPool.write { db in
                try db.execute(
                    sql: "DELETE FROM message WHERE accountID = ? AND folderPath = 'INBOX' AND uid IN (4, 7)",
                    arguments: [accountID])
            }
            h.server.state.withLock { $0.fetchedRanges.removeAll() }

            await h.engine.syncNow(accountID: gmail.id)

            #expect(try await h.uids(gmail, "INBOX") == Array(1...10))
            #expect(h.server.state.withLock { $0.fetchedRanges.map(\.2) } == [4...7])
        }
    }

    @Test func deletionsAndFlagChangesAreApplied() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 20)
            await h.engine.syncNow(accountID: gmail.id)
            try await h.store.storeRawBody(rawMessage(subject: "s", body: "b"), for: h.messages(gmail, "INBOX").first { $0.uid == 5 }!)

            h.server.deleteMessages(gmail.id, "INBOX", uids: [5, 6])
            h.server.setFlags(gmail.id, "INBOX", uid: 7, [.seen, .flagged])
            await h.engine.syncNow(accountID: gmail.id)

            let messages = try await h.messages(gmail, "INBOX")
            #expect(Set(messages.map(\.uid)) == Set(1...20).subtracting([5, 6]))
            #expect(messages.first { $0.uid == 7 }?.flags == [.seen, .flagged])
            #expect(try await h.folder(gmail, "INBOX").unseenCount == 17)
            #expect(try h.store.bodyFileNames().isEmpty)
        }
    }

    @Test func loadOlderFetchesNextPageBelowWindow() async throws {
        try await withHarness(pageSize: 50) { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 120)
            await h.engine.syncNow(accountID: gmail.id)
            let firstPage = try await h.uids(gmail, "INBOX")
            #expect(firstPage == Array(71...120))

            let folderID = makeFolder(gmail.id, "INBOX").id
            await h.engine.loadOlder(folderID: folderID)
            let secondPage = try await h.uids(gmail, "INBOX")
            let secondLowest = try await h.folder(gmail, "INBOX").lowestSyncedUID
            #expect(secondPage == Array(21...120))
            #expect(secondLowest == 21)

            await h.engine.loadOlder(folderID: folderID)
            let lastPage = try await h.uids(gmail, "INBOX")
            let lastLowest = try await h.folder(gmail, "INBOX").lowestSyncedUID
            #expect(lastPage == Array(1...120))
            #expect(lastLowest == 1)

            // Nothing older left: no further fetch.
            h.server.state.withLock { $0.fetchedRanges.removeAll() }
            await h.engine.loadOlder(folderID: folderID)
            #expect(h.server.state.withLock { $0.fetchedRanges.isEmpty })

            // The refreshed window now covers everything loaded.
            h.server.deleteMessages(gmail.id, "INBOX", uids: [2])
            await h.engine.syncNow(accountID: gmail.id)
            let afterDeletion = try await h.uids(gmail, "INBOX")
            #expect(afterDeletion.count == 119)
        }
    }

    @Test func uidValidityChangeResyncsFolder() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 10)
            h.server.deleteMessages(gmail.id, "INBOX", uids: [1, 2, 3])
            await h.engine.syncNow(accountID: gmail.id)
            #expect(try await h.uids(gmail, "INBOX") == Array(4...10))

            h.server.changeUIDValidity(gmail.id, "INBOX", to: 42)
            await h.engine.syncNow(accountID: gmail.id)

            let folder = try await h.folder(gmail, "INBOX")
            #expect(folder.uidValidity == 42)
            let messages = try await h.messages(gmail, "INBOX")
            #expect(Set(messages.map(\.uid)) == Set(1...7))
            #expect(messages.allSatisfy { $0.uidValidity == 42 })
        }
    }

    @Test func authFailureNeedsAuthenticationWhileOtherAccountSyncs() async throws {
        let noCredential = makeAccount("nocredential")
        try await withHarness(accounts: [gmail, other, noCredential]) { h in
            for account in [gmail, other, noCredential] {
                h.server.addFolder(makeFolder(account.id, "INBOX", role: .inbox))
                h.server.addMessages(account.id, "INBOX", count: 5)
            }
            h.server.reject(other.id)
            try h.credentials.delete(for: noCredential.id)

            await h.engine.syncNow(accountID: nil)

            #expect(try await h.uids(gmail, "INBOX").count == 5)
            let states = try #require(await firstValue(of: h.engine.states()) { _ in true })
            #expect(states[other.id] == .needsAuthentication)
            #expect(states[noCredential.id] == .needsAuthentication)
            #expect(isSynced(states[gmail.id]))
        }
    }

    @Test func otherErrorsBecomeFailed() {
        let timeout = IMAPError.timeout("UID FETCH")
        #expect(DefaultMailSyncEngine.failureState(for: timeout) == .failed(message: timeout.localizedDescription))
        #expect(DefaultMailSyncEngine.failureState(for: CancellationError()) == nil)
        #expect(DefaultMailSyncEngine.failureState(for: IMAPError.authenticationFailed("no")) == .needsAuthentication)
    }

    @Test func droppedSessionReconnectsOnce() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 3)
            await h.engine.syncNow(accountID: gmail.id)
            #expect(h.server.connectCount(gmail.id) == 1)

            h.server.dropConnections(gmail.id)
            h.server.addMessages(gmail.id, "INBOX", count: 2)
            await h.engine.syncNow(accountID: gmail.id)

            #expect(h.server.connectCount(gmail.id) == 2)
            let uids = try await h.uids(gmail, "INBOX")
            #expect(uids == Array(1...5))
            #expect(isSynced(await h.state(gmail)))
            #expect(await h.engine.sessionPool.liveSessionCount == 1)
        }
    }

    @Test func accountsChangedPurgesRemovedAndSyncsAdded() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 4)
            await h.engine.syncNow(accountID: nil)
            #expect(try await h.store.messageCount(accountID: gmail.id) == 4)

            try h.accounts.delete(id: gmail.id)
            try h.accounts.save(other)
            try h.credentials.save(.password("secret"), for: other.id)
            h.server.addFolder(makeFolder(other.id, "INBOX", role: .inbox))
            h.server.addMessages(other.id, "INBOX", count: 2)

            await h.engine.accountsChanged()
            #expect(try await h.store.messageCount(accountID: gmail.id) == 0)
            #expect(try await h.store.accountIDsWithData().contains(gmail.id) == false)
            #expect(await h.engine.sessionPool.liveSessionCount <= 1)

            let states = await firstValue(of: h.engine.states()) { isSynced($0[other.id]) }
            #expect(states?[gmail.id] == nil)
            #expect(try await h.store.messageCount(accountID: other.id) == 2)
        }
    }

    @Test func startSyncsPeriodicallyAndStopLogsOut() async throws {
        try await withTemporaryStore { store in
            let server = FakeIMAPServer()
            server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            server.addMessages(gmail.id, "INBOX", count: 1)
            let engine = DefaultMailSyncEngine(
                accounts: InMemoryAccountRepository([gmail]),
                credentials: DefaultCredentialProvider(store: InMemoryCredentialStore([gmail.id: .password("x")])),
                sessionFactory: server, store: store, syncInterval: .milliseconds(100))
            let library = GRDBMailLibrary(store: store, accounts: InMemoryAccountRepository([gmail]), sessionPool: engine.sessionPool)
            let inboxID = makeFolder(gmail.id, "INBOX").id
            await engine.start()
            _ = await firstValue(of: library.messages(folderID: inboxID, limit: 10)) { $0.count == 1 }
            // No syncNow: a later periodic round has to pick up the second message.
            server.addMessages(gmail.id, "INBOX", count: 1)
            let messages = await firstValue(of: library.messages(folderID: inboxID, limit: 10)) { $0.count == 2 }
            #expect(messages?.count == 2)
            #expect(server.connectCount(gmail.id) == 1)
            await engine.stop()
            #expect(await engine.sessionPool.liveSessionCount == 0)
        }
    }
}
