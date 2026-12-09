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
        #expect(applied == ["v1", "v2", "v3"])
        #expect(Set(tables).isSuperset(of: ["folder", "message", "accountTransport", "messageAddress"]))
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
}
