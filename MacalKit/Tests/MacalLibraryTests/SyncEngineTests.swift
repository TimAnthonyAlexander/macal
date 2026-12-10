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
            // Read, so no unread message below the window is cached on top of the page.
            h.server.addMessages(gmail.id, "INBOX", count: 500, flags: .seen)
            h.server.addMessages(gmail.id, "Sparse", uids: (1...400).map { UInt32($0) * 37 }, flags: .seen)
            h.server.addMessages(gmail.id, "Small", count: 12)
            h.server.setFlags(gmail.id, "INBOX", uid: 500, [])

            await h.engine.syncNow(accountID: gmail.id)

            let inbox = try await h.folder(gmail, "INBOX")
            #expect(try await h.uids(gmail, "INBOX") == Array(301...500))
            #expect(inbox.highestSyncedUID == 500)
            #expect(inbox.lowestSyncedUID == 301)
            #expect(inbox.uidNext == 501)
            #expect(inbox.unseenCount == 1)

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

    @Test func newUnreadInboxMailIsReportedButNotOnFirstSync() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addFolder(makeFolder(gmail.id, "Other"))
            h.server.addMessages(gmail.id, "INBOX", count: 5)
            var newMail = h.engine.newMail().makeAsyncIterator()
            await h.engine.syncNow(accountID: gmail.id)

            h.server.addMessages(gmail.id, "INBOX", count: 2)
            h.server.addMessages(gmail.id, "INBOX", count: 1, flags: .seen)
            h.server.addMessages(gmail.id, "Other", count: 3)
            await h.engine.syncNow(accountID: gmail.id)

            // The first batch is the second sync's: the first sync reported nothing.
            let batch = try #require(await newMail.next())
            #expect(batch.map(\.uid) == [6, 7])
            #expect(batch.allSatisfy { $0.folderPath == "INBOX" })
        }
    }

    @Test func freshMailSkipsReadAndMovedMessages() {
        let unread = makeSummary(gmail.id, "INBOX", uid: 1)
        let read = makeSummary(gmail.id, "INBOX", uid: 2, flags: .seen)
        let moved = makeSummary(gmail.id, "INBOX", uid: 3)
        let fresh = FolderSyncer.freshMail(among: [unread, read, moved]) { $0 == moved.messageID }
        #expect(fresh == [unread])
    }

    @Test func movedMessageIsRememberedByMessageID() async throws {
        try await withTemporaryStore { store in
            let message = makeSummary(gmail.id, "INBOX", uid: 1)
            try await store.replaceFolders(accountID: gmail.id, with: [makeFolder(gmail.id, "INBOX", role: .inbox)])
            _ = try await store.beginFolderSync(
                accountID: gmail.id, path: "INBOX",
                status: FolderStatus(uidValidity: 1, uidNext: 2, messageCount: 1, unseenCount: 1))
            try await store.applySync(accountID: gmail.id, path: "INBOX", uidValidity: 1, upserting: [message])
            #expect(!store.wasRecentlyMoved(messageID: message.messageID))
            _ = try await store.beginRemoval(of: [message])
            #expect(store.wasRecentlyMoved(messageID: message.messageID))
            #expect(!store.wasRecentlyMoved(messageID: nil))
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
            h.server.addMessages(gmail.id, "INBOX", count: 120, flags: .seen)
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

    // MARK: - Unread below the window

    /// 218 messages, the newest 200 read, the 18 oldest unread: all 18 end up cached.
    private func seedJunk(_ h: Harness) {
        h.server.addFolder(makeFolder(gmail.id, "Junk", role: .junk))
        h.server.addMessages(gmail.id, "Junk", count: 18)
        h.server.addMessages(gmail.id, "Junk", count: 200, flags: .seen)
    }

    private func unread(_ h: Harness, _ path: String) async throws -> [UInt32] {
        try await h.messages(gmail, path).filter { !$0.flags.contains(.seen) }.map(\.uid).sorted()
    }

    @Test func unreadBelowWindowIsCached() async throws {
        try await withHarness { h in
            seedJunk(h)
            await h.engine.syncNow(accountID: gmail.id)

            let folder = try await h.folder(gmail, "Junk")
            #expect(folder.unseenCount == 18)
            #expect(folder.lowestSyncedUID == 19)
            #expect(folder.highestSyncedUID == 218)
            #expect(try await unread(h, "Junk") == Array(1...18))
            #expect(try await h.uids(gmail, "Junk") == Array(1...218))

            let library = GRDBMailLibrary(store: h.store, accounts: h.accounts, sessionPool: h.engine.sessionPool)
            let listed = await firstValue(of: library.messages(folderID: makeFolder(gmail.id, "Junk").id, limit: 1_000)) { _ in true }
            #expect(Set(listed?.filter { !$0.flags.contains(.seen) }.map(\.uid) ?? []) == Set(1...18))

            // Nothing missing any more: the next sync does not search or fetch summaries.
            h.server.state.withLock { $0.fetchedRanges.removeAll(); $0.unseenSearchCount = 0 }
            await h.engine.syncNow(accountID: gmail.id)
            #expect(h.server.state.withLock { $0.unseenSearchCount } == 0)
            #expect(h.server.state.withLock { $0.fetchedRanges.isEmpty })
        }
    }

    @Test func unreadBelowWindowReadElsewhereBecomesRead() async throws {
        try await withHarness { h in
            seedJunk(h)
            await h.engine.syncNow(accountID: gmail.id)

            h.server.setFlags(gmail.id, "Junk", uid: 3, [.seen, .flagged])
            h.server.setFlags(gmail.id, "Junk", uid: 10, .seen)
            await h.engine.syncNow(accountID: gmail.id)

            let messages = try await h.messages(gmail, "Junk")
            #expect(messages.first { $0.uid == 3 }?.flags == [.seen, .flagged])
            #expect(messages.first { $0.uid == 10 }?.flags == .seen)
            #expect(try await unread(h, "Junk") == Array(1...18).filter { $0 != 3 && $0 != 10 })
            #expect(try await h.folder(gmail, "Junk").unseenCount == 16)
            // Still read-only rows outside the window; the window bound did not move.
            #expect(try await h.folder(gmail, "Junk").lowestSyncedUID == 19)
        }
    }

    @Test func deletedUnreadBelowWindowDisappears() async throws {
        try await withHarness { h in
            seedJunk(h)
            await h.engine.syncNow(accountID: gmail.id)
            let row = try #require(try await h.messages(gmail, "Junk").first { $0.uid == 5 })
            try await h.store.storeRawBody(rawMessage(subject: "s", body: "b"), for: row)

            h.server.deleteMessages(gmail.id, "Junk", uids: [5, 6])
            await h.engine.syncNow(accountID: gmail.id)

            #expect(try await unread(h, "Junk") == Array(1...18).filter { $0 != 5 && $0 != 6 })
            #expect(try await h.uids(gmail, "Junk").count == 216)
            #expect(try h.store.bodyFileNames().isEmpty)
        }
    }

    @Test func unreadMarkedUnreadElsewhereBelowWindowIsCached() async throws {
        try await withHarness { h in
            seedJunk(h)
            h.server.addMessages(gmail.id, "Junk", count: 1, flags: .seen)  // 219
            await h.engine.syncNow(accountID: gmail.id)
            let folder = try await h.folder(gmail, "Junk")
            #expect(folder.lowestSyncedUID == 20)
            let before = try await h.uids(gmail, "Junk")
            #expect(before == Array(1...18) + Array(20...219))

            h.server.setFlags(gmail.id, "Junk", uid: 19, [])
            await h.engine.syncNow(accountID: gmail.id)
            let after = try await unread(h, "Junk")
            #expect(after == Array(1...19))
        }
    }

    @Test func loadOlderPagesCorrectlyOverSparseUnreadRows() async throws {
        try await withHarness(pageSize: 50) { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 120, flags: .seen)
            h.server.setFlags(gmail.id, "INBOX", uid: 5, [])
            h.server.setFlags(gmail.id, "INBOX", uid: 30, [.flagged])
            await h.engine.syncNow(accountID: gmail.id)
            let first = try await h.uids(gmail, "INBOX")
            let firstLowest = try await h.folder(gmail, "INBOX").lowestSyncedUID
            #expect(first == [5, 30] + Array(71...120))
            #expect(firstLowest == 71)

            let folderID = makeFolder(gmail.id, "INBOX").id
            await h.engine.loadOlder(folderID: folderID)
            let second = try await h.uids(gmail, "INBOX")
            let secondLowest = try await h.folder(gmail, "INBOX").lowestSyncedUID
            let flagged = try await h.messages(gmail, "INBOX").first { $0.uid == 30 }
            #expect(second == [5] + Array(21...120))
            #expect(secondLowest == 21)
            #expect(flagged?.flags == [.flagged])

            await h.engine.loadOlder(folderID: folderID)
            let last = try await h.uids(gmail, "INBOX")
            let lastLowest = try await h.folder(gmail, "INBOX").lowestSyncedUID
            #expect(last == Array(1...120))
            #expect(lastLowest == 1)

            h.server.state.withLock { $0.fetchedRanges.removeAll() }
            await h.engine.loadOlder(folderID: folderID)
            #expect(h.server.state.withLock { $0.fetchedRanges.isEmpty })
        }
    }

    @Test func unreadBelowWindowIsCapped() async throws {
        try await withHarness { h in
            let limit = FolderSyncer.belowWindowLimit
            let total = limit + 300
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: total)
            await h.engine.syncNow(accountID: gmail.id)

            // Window: the newest 200. Below it: the newest `limit` of the other unread.
            let windowLow = UInt32(total - 199)
            let capLow = windowLow - UInt32(limit)
            #expect(try await h.folder(gmail, "INBOX").lowestSyncedUID == windowLow)
            #expect(try await h.uids(gmail, "INBOX") == Array(capLow...UInt32(total)))
            #expect(try await h.folder(gmail, "INBOX").unseenCount == total)

            // At the cap the UNSEEN search is skipped.
            h.server.state.withLock { $0.unseenSearchCount = 0 }
            await h.engine.syncNow(accountID: gmail.id)
            #expect(h.server.state.withLock { $0.unseenSearchCount } == 0)

            // One below the window read elsewhere: room for one more unread, the read row goes.
            h.server.setFlags(gmail.id, "INBOX", uid: windowLow - 1, .seen)
            await h.engine.syncNow(accountID: gmail.id)
            #expect(h.server.state.withLock { $0.unseenSearchCount } == 1)
            let below = try await h.uids(gmail, "INBOX").filter { $0 < windowLow }
            #expect(below.count == limit)
            #expect(below == Array((capLow - 1)...(windowLow - 2)))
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

    @Test func idleChangeSyncsTheInboxAndReportsNewMail() async throws {
        try await withTemporaryStore { store in
            let server = FakeIMAPServer()
            let idle = FakeWriteServer()
            server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            server.addMessages(gmail.id, "INBOX", count: 1)
            let engine = DefaultMailSyncEngine(
                accounts: InMemoryAccountRepository([gmail]),
                credentials: DefaultCredentialProvider(store: InMemoryCredentialStore([gmail.id: .password("x")])),
                sessionFactory: server, store: store, syncInterval: .seconds(3600), idleSessions: idle)
            let library = GRDBMailLibrary(store: store, accounts: InMemoryAccountRepository([gmail]), sessionPool: engine.sessionPool)
            let inboxID = makeFolder(gmail.id, "INBOX").id
            var newMail = engine.newMail().makeAsyncIterator()
            await engine.start()
            _ = await firstValue(of: library.messages(folderID: inboxID, limit: 10)) { $0.count == 1 }
            #expect(await waitUntil { idle.state.withLock { !$0.idledFolders.isEmpty } })

            // No periodic sync for an hour: only the IDLE change can bring this message in.
            server.addMessages(gmail.id, "INBOX", count: 1)
            idle.state.withLock { $0.idleChanges = 1 }
            let batch = await newMail.next()
            #expect(batch?.map(\.uid) == [2])
            #expect(idle.state.withLock { $0.idledFolders.allSatisfy { $0 == "INBOX" } })
            await engine.stop()
        }
    }

    // MARK: - Previews

    private func previews(_ h: Harness, _ path: String) async throws -> [UInt32: String?] {
        Dictionary(uniqueKeysWithValues: try await h.messages(gmail, path).map { ($0.uid, $0.preview) })
    }

    @Test func syncFillsPreviewsNewestFirstWithinTheCap() async throws {
        let limit = FolderSyncer.previewLimit
        try await withHarness(pageSize: limit + 100) { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: limit + 100, flags: .seen)
            await h.engine.syncNow(accountID: gmail.id)

            var stored = try await previews(h, "INBOX")
            #expect(stored.count == limit + 100)
            let filled = stored.filter { $0.value != nil }.keys.sorted()
            // The newest `previewLimit`, in batches of `previewBatchSize`, newest first.
            #expect(filled == Array(101...UInt32(limit + 100)))
            #expect(stored[UInt32(limit + 100)] == "Preview \(limit + 100)")
            let requests = h.server.state.withLock { $0.previewRequests }
            #expect(requests.map(\.1.count) == Array(repeating: FolderSyncer.previewBatchSize, count: limit / FolderSyncer.previewBatchSize))
            #expect(requests.first?.1.first == UInt32(limit + 100))

            // The next sync continues with the rest and asks for nothing already filled.
            h.server.state.withLock { $0.previewRequests.removeAll() }
            await h.engine.syncNow(accountID: gmail.id)
            stored = try await previews(h, "INBOX")
            #expect(stored.values.allSatisfy { $0 != nil })
            #expect(h.server.state.withLock { $0.previewRequests.flatMap(\.1) }.sorted() == Array(1...100))

            // Nothing missing: no preview fetch at all.
            h.server.state.withLock { $0.previewRequests.removeAll() }
            await h.engine.syncNow(accountID: gmail.id)
            #expect(h.server.state.withLock { $0.previewRequests.isEmpty })
        }
    }

    @Test func newMessagesGetPreviewsAndKeepThemAcrossSyncs() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addMessages(gmail.id, "INBOX", count: 5)
            await h.engine.syncNow(accountID: gmail.id)
            h.server.addMessages(gmail.id, "INBOX", count: 2)
            h.server.setFlags(gmail.id, "INBOX", uid: 1, .seen)
            h.server.state.withLock { $0.previewRequests.removeAll() }
            await h.engine.syncNow(accountID: gmail.id)

            let stored = try await previews(h, "INBOX")
            #expect(stored.count == 7)
            #expect(stored.allSatisfy { $0.value == "Preview \($0.key)" })
            #expect(h.server.state.withLock { $0.previewRequests.map(\.1) } == [[7, 6]])
            #expect(try await h.messages(gmail, "INBOX").first { $0.uid == 1 }?.flags == .seen)
        }
    }

    @Test func loadOlderAndUnreadBackfillGetPreviews() async throws {
        try await withHarness(pageSize: 50) { h in
            seedJunk(h)
            await h.engine.syncNow(accountID: gmail.id)
            // The window (UIDs 169...218) and the 18 unread rows below it.
            var stored = try await previews(h, "Junk")
            #expect(stored.count == 68)
            #expect(stored.values.allSatisfy { $0 != nil })

            await h.engine.loadOlder(folderID: makeFolder(gmail.id, "Junk").id)
            stored = try await previews(h, "Junk")
            #expect(stored.count == 118)
            #expect(stored.values.allSatisfy { $0 != nil })
        }
    }

    @Test func previewFailureDoesNotFailTheSync() async throws {
        try await withHarness { h in
            h.server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            h.server.addFolder(makeFolder(gmail.id, "Archive", role: .archive))
            h.server.addMessages(gmail.id, "INBOX", count: 3)
            h.server.addMessages(gmail.id, "Archive", count: 2)
            h.server.state.withLock { $0.previewError = .commandFailed(command: "UID FETCH", message: "nope") }
            await h.engine.syncNow(accountID: gmail.id)

            #expect(isSynced(await h.state(gmail)))
            #expect(try await h.uids(gmail, "Archive") == [1, 2])
            let before = try await previews(h, "INBOX")
            #expect(before.values.allSatisfy { $0 == nil })

            h.server.state.withLock { $0.previewError = nil }
            await h.engine.syncNow(accountID: gmail.id)
            let inbox = try await previews(h, "INBOX")
            let archive = try await previews(h, "Archive")
            #expect(inbox.values.allSatisfy { $0 != nil })
            #expect(archive.values.allSatisfy { $0 != nil })
        }
    }
}
