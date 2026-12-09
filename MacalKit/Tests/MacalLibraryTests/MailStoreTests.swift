import Foundation
import GRDB
import MacalCore
import Testing
@testable import MacalLibrary

@Suite(.timeLimit(.minutes(1)))
struct MailStoreTests {
    let account = UUID()

    @Test func migrationsCreateSchemaAndReopen() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "macal-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try MailStore(directory: directory)
        let (applied, tables, journalMode) = try await store.dbPool.read { db in
            (
                try MailStore.migrator.appliedIdentifiers(db),
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"),
                try String.fetchOne(db, sql: "PRAGMA journal_mode")
            )
        }
        #expect(applied == ["v1", "v2", "v3", "v4", "v5"])
        #expect(Set(tables).isSuperset(of: ["folder", "message", "accountTransport", "messageAddress", "messageSearch"]))
        #expect(journalMode == "wal")
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "mail.sqlite").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "bodies").path(percentEncoded: false)))

        try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [makeSummary(account, "INBOX", uid: 1)])
        let reopened = try MailStore(directory: directory)
        #expect(try await reopened.messageCount() == 1)
    }

    @Test func upsertDeduplicatesAndUpdates() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(account, "INBOX", role: .inbox)
            let summaries = (1...5).map { makeSummary(account, "INBOX", uid: $0) }
            try await seed(store, folders: [inbox], summaries: summaries)
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: summaries)
            #expect(try await store.messageCount() == 5)

            var changed = summaries[2]
            changed.flags = [.seen, .flagged]
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [changed])
            let stored = try await store.dbPool.read { db in
                try MailStore.fetchMessages(db, accountID: account, path: "INBOX", limit: 10)
            }
            #expect(stored.count == 5)
            #expect(stored.first { $0.uid == 3 }?.flags == [.seen, .flagged])
            #expect(stored.first { $0.uid == 3 } == changed)

            // Summaries of another UIDVALIDITY are ignored.
            try await store.applySync(
                accountID: account, path: "INBOX", uidValidity: 1,
                upserting: [makeSummary(account, "INBOX", uidValidity: 2, uid: 9)])
            #expect(try await store.messageCount() == 5)
        }
    }

    @Test func uidValidityChangeDropsMessagesAndBodies() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(account, "INBOX", role: .inbox)
            let summaries = (1...3).map { makeSummary(account, "INBOX", uid: $0) }
            try await seed(store, folders: [inbox], summaries: summaries)
            try await store.storeRawBody(rawMessage(subject: "a", body: "b"), for: summaries[0])
            #expect(try store.bodyFileNames().count == 1)

            let folder = try await store.beginFolderSync(
                accountID: account, path: "INBOX",
                status: FolderStatus(uidValidity: 7, uidNext: 10, messageCount: 3, unseenCount: 2))
            #expect(folder?.uidValidity == 7)
            #expect(folder?.highestSyncedUID == nil)
            #expect(folder?.lowestSyncedUID == nil)
            #expect(folder?.unseenCount == 2)
            #expect(try await store.messageCount() == 0)
            #expect(try store.bodyFileNames().isEmpty)

            // Same UIDVALIDITY again keeps everything.
            try await store.applySync(
                accountID: account, path: "INBOX", uidValidity: 7,
                upserting: [makeSummary(account, "INBOX", uidValidity: 7, uid: 1)], highestSyncedUID: 9, lowestSyncedUID: 1)
            let again = try await store.beginFolderSync(
                accountID: account, path: "INBOX",
                status: FolderStatus(uidValidity: 7, uidNext: 10, messageCount: 1, unseenCount: 1))
            #expect(again?.highestSyncedUID == 9)
            #expect(try await store.messageCount() == 1)
        }
    }

    @Test func purgeAccountRemovesRowsAndBodies() async throws {
        try await withTemporaryStore { store in
            let other = UUID()
            let mine = (1...3).map { makeSummary(account, "INBOX", uid: $0) }
            let theirs = (1...2).map { makeSummary(other, "INBOX", uid: $0) }
            try await seed(
                store, folders: [makeFolder(account, "INBOX", role: .inbox), makeFolder(account, "Sent", role: .sent),
                                 makeFolder(other, "INBOX", role: .inbox)],
                summaries: mine + theirs)
            try await store.storeRawBody(rawMessage(subject: "1", body: "x"), for: mine[0])
            try await store.storeRawBody(rawMessage(subject: "2", body: "y"), for: mine[1])
            try await store.storeRawBody(rawMessage(subject: "3", body: "z"), for: theirs[0])
            #expect(try store.bodyFileNames().count == 3)

            try await store.purgeAccount(account)

            #expect(try await store.messageCount(accountID: account) == 0)
            #expect(try await store.storedFolders(accountID: account).isEmpty)
            #expect(try await store.messageCount(accountID: other) == 2)
            #expect(try await store.accountIDsWithData() == [other])
            #expect(try store.bodyFileNames() == [MailStore.bodyFileName(for: theirs[0])])
            #expect(try await store.rawBody(for: theirs[0]) != nil)
        }
    }

    @Test func removedFolderTakesMessagesAndBodies() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(account, "INBOX", role: .inbox)
            let old = makeFolder(account, "Old")
            let summaries = [makeSummary(account, "INBOX", uid: 1), makeSummary(account, "Old", uid: 1)]
            try await seed(store, folders: [inbox, old], summaries: summaries)
            try await store.storeRawBody(rawMessage(subject: "s", body: "b"), for: summaries[1])

            try await store.replaceFolders(accountID: account, with: [inbox])

            #expect(try await store.storedFolders(accountID: account).map(\.folder.path) == ["INBOX"])
            #expect(try await store.messageCount() == 1)
            #expect(try store.bodyFileNames().isEmpty)
        }
    }

    @Test func deletedMessagesTakeTheirBodies() async throws {
        try await withTemporaryStore { store in
            let summaries = (1...2).map { makeSummary(account, "INBOX", uid: $0) }
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: summaries)
            try await store.storeRawBody(rawMessage(subject: "s", body: "b"), for: summaries[0])
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [], deletingUIDs: [1])
            #expect(try await store.messageCount() == 1)
            #expect(try store.bodyFileNames().isEmpty)

            // A body for a message that no longer exists is not kept.
            try await store.storeRawBody(rawMessage(subject: "s", body: "b"), for: summaries[0])
            #expect(try store.bodyFileNames().isEmpty)
        }
    }

    @Test func orphanBodiesAreSweptOnOpen() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "macal-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MailStore(directory: directory)
        let summary = makeSummary(account, "INBOX", uid: 1)
        try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [summary])
        try await store.storeRawBody(rawMessage(subject: "s", body: "b"), for: summary)
        try Data("orphan".utf8).write(to: store.bodiesDirectory.appending(path: "orphan.eml"))
        #expect(try store.bodyFileNames().count == 2)

        let reopened = try MailStore(directory: directory)
        #expect(try reopened.bodyFileNames() == [MailStore.bodyFileName(for: summary)])
    }

    @Test func foldersAreOrderedInboxFirstThenRoles() async throws {
        try await withTemporaryStore { store in
            let folders = [
                makeFolder(account, "Zeta"), makeFolder(account, "Trash", role: .trash),
                makeFolder(account, "Alpha"), makeFolder(account, "Sent", role: .sent),
                makeFolder(account, "INBOX", role: .inbox), makeFolder(account, "Drafts", role: .drafts),
            ]
            try await store.replaceFolders(accountID: account, with: folders)
            let paths = try await store.storedFolders(accountID: account).map(\.folder.path)
            #expect(paths == ["INBOX", "Drafts", "Sent", "Trash", "Alpha", "Zeta"])
        }
    }

    // MARK: - Previews

    private func stored(_ store: MailStore, _ path: String = "INBOX") async throws -> [UInt32: MessageSummary] {
        let rows = try await store.dbPool.read { db in
            try MailStore.fetchMessages(db, accountID: account, path: path, limit: 1_000)
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.uid, $0) })
    }

    @Test func migrationAddsPreviewColumnToExistingRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "macal-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "mail.sqlite").path(percentEncoded: false)
        do {
            let queue = try DatabaseQueue(path: path)
            try MailStore.migrator.migrate(queue, upTo: "v3")
            try await queue.write { db in
                try db.execute(sql: """
                    INSERT INTO folder (accountID, path, displayName, role, isSelectable, uidValidity) VALUES (?, 'INBOX', 'Inbox', 'inbox', 1, 1);
                    INSERT INTO message (accountID, folderPath, uidValidity, uid, subject, fromJSON, toJSON, ccJSON, date, flags, size, hasAttachments)
                    VALUES (?, 'INBOX', 1, 7, 'Old', '[]', '[]', '[]', 0, 0, 10, 0);
                    """, arguments: [account.uuidString, account.uuidString])
            }
        }

        let store = try MailStore(directory: directory)
        let rows = try await stored(store)
        #expect(rows[7]?.subject == "Old")
        #expect(rows[7]?.preview == nil)
        #expect(try await store.uidsLackingPreview(accountID: account, path: "INBOX", uidValidity: 1, limit: 10) == [7])
    }

    @Test func upsertKeepsPreviewWhenTheNewSummaryHasNone() async throws {
        try await withTemporaryStore { store in
            var first = makeSummary(account, "INBOX", uid: 1)
            first.preview = "Hello there"
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [first, makeSummary(account, "INBOX", uid: 2)])
            #expect(try await stored(store)[1]?.preview == "Hello there")
            #expect(try await stored(store)[2]?.preview == nil)

            // A re-fetched summary (no preview) with a flag change keeps the stored preview.
            var refetched = makeSummary(account, "INBOX", uid: 1)
            refetched.flags = .seen
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [refetched])
            #expect(try await stored(store)[1]?.preview == "Hello there")
            #expect(try await stored(store)[1]?.flags == .seen)

            // A summary that does carry a preview replaces it.
            refetched.preview = "Changed"
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [refetched])
            #expect(try await stored(store)[1]?.preview == "Changed")
        }
    }

    @Test func storePreviewsFillsOnlyMissingNewestFirst() async throws {
        try await withTemporaryStore { store in
            var summaries = (1...5).map { makeSummary(account, "INBOX", uid: $0) }
            summaries[0].preview = "Kept"
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: summaries)

            #expect(try await store.uidsLackingPreview(accountID: account, path: "INBOX", uidValidity: 1, limit: 3) == [5, 4, 3])
            #expect(try await store.uidsLackingPreview(
                accountID: account, path: "INBOX", uidValidity: 1, among: [1, 2, 4, 99], limit: 10) == [4, 2])
            #expect(try await store.uidsLackingPreview(accountID: account, path: "INBOX", uidValidity: 1, among: [], limit: 10).isEmpty)
            #expect(try await store.uidsLackingPreview(accountID: account, path: "INBOX", uidValidity: 2, limit: 10).isEmpty)

            try await store.storePreviews(accountID: account, path: "INBOX", uidValidity: 1, [1: "Overwritten?", 2: "Two", 3: "", 99: "Gone"])
            // Another UIDVALIDITY names other messages: ignored.
            try await store.storePreviews(accountID: account, path: "INBOX", uidValidity: 2, [4: "Wrong"])
            let rows = try await stored(store)
            #expect(rows[1]?.preview == "Kept")
            #expect(rows[2]?.preview == "Two")
            #expect(rows[3]?.preview == "")
            #expect(rows[4]?.preview == nil)
            #expect(try await store.uidsLackingPreview(accountID: account, path: "INBOX", uidValidity: 1, limit: 10) == [5, 4])

            // A preview from the whole message fills a missing or empty one, never a real one.
            try await store.storePreview("From content", for: summaries[2])
            try await store.storePreview("From content", for: summaries[0])
            try await store.storePreview("From content", for: summaries[4])
            let after = try await stored(store)
            #expect(after[3]?.preview == "From content")
            #expect(after[1]?.preview == "Kept")
            #expect(after[5]?.preview == "From content")
        }
    }
}
