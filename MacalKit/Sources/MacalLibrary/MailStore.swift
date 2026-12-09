import CryptoKit
import Foundation
import GRDB
import MacalCore
import Synchronization

/// The local mail cache: folders and message summaries in SQLite (`<directory>/mail.sqlite`,
/// WAL via `DatabasePool`), raw message bodies as files in `<directory>/bodies/`.
///
/// Bodies are files rather than blobs because they are written once, read whole and can be
/// large: keeping them out of SQLite keeps the database small, so WAL checkpoints, reads of the
/// message list and ValueObservation refetches never page through megabytes of attachments.
/// Each file is named by the SHA-256 of the message key (`MessageSummary.id`); the message row
/// records the file name in `bodyFile`. Every delete collects the file names of the rows it
/// removes in the same transaction and deletes those files after the commit; files left over
/// by a crash are swept when the store opens.
public final class MailStore: Sendable {
    /// `~/Library/Application Support/Macal/`.
    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Macal", directoryHint: .isDirectory)
    }

    public let directory: URL
    let bodiesDirectory: URL
    let dbPool: DatabasePool
    /// Optimistic changes whose server side is still running. Read and written only inside
    /// `dbPool.write`, so a sync result is applied either before a change or after it.
    let pending = Mutex(PendingChanges())

    /// Opens (or creates) the store in `directory` and migrates it.
    public init(directory: URL = MailStore.defaultDirectory) throws {
        self.directory = directory
        self.bodiesDirectory = directory.appending(path: "bodies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bodiesDirectory, withIntermediateDirectories: true)
        let path = directory.appending(path: "mail.sqlite", directoryHint: .notDirectory).path(percentEncoded: false)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        dbPool = try DatabasePool(path: path, configuration: configuration)
        try Self.migrator(bodiesDirectory: bodiesDirectory).migrate(dbPool)
        try sweepOrphanBodies()
    }

    // MARK: - Schema

    /// The migrations without access to body files (`v5` then indexes no bodies).
    static var migrator: DatabaseMigrator { migrator(bodiesDirectory: nil) }

    /// - Parameter bodiesDirectory: Where `v5` reads already downloaded bodies to index them.
    static func migrator(bodiesDirectory: URL?) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "folder") { t in
                t.column("accountID", .text).notNull()
                t.column("path", .text).notNull()
                t.column("displayName", .text).notNull()
                t.column("delimiter", .text)
                t.column("role", .text).notNull()
                t.column("isSelectable", .boolean).notNull()
                t.column("uidValidity", .integer)
                t.column("uidNext", .integer)
                // The cached window: every message with lowestSyncedUID <= uid <= highestSyncedUID
                // that exists on the server is cached. Both nil until the first sync. Rows below
                // lowestSyncedUID can exist too: unread messages `FolderSyncer` caches outside
                // the window.
                t.column("highestSyncedUID", .integer)
                t.column("lowestSyncedUID", .integer)
                t.column("unseenCount", .integer).notNull().defaults(to: 0)
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
                t.primaryKey(["accountID", "path"])
            }
            try db.create(index: "folder_on_role", on: "folder", columns: ["role"])

            try db.create(table: "message") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("accountID", .text).notNull()
                t.column("folderPath", .text).notNull()
                t.column("uidValidity", .integer).notNull()
                t.column("uid", .integer).notNull()
                t.column("messageID", .text)
                t.column("subject", .text).notNull()
                t.column("fromJSON", .text).notNull()
                t.column("toJSON", .text).notNull()
                t.column("ccJSON", .text).notNull()
                t.column("date", .double).notNull()
                t.column("flags", .integer).notNull()
                t.column("size", .integer).notNull()
                t.column("hasAttachments", .boolean).notNull()
                t.column("bodyFile", .text)
                t.uniqueKey(["accountID", "folderPath", "uidValidity", "uid"])
                t.foreignKey(
                    ["accountID", "folderPath"], references: "folder", columns: ["accountID", "path"],
                    onDelete: .cascade
                )
            }
            try db.create(index: "message_on_folder_date", on: "message", columns: ["accountID", "folderPath", "date"])
            try db.create(index: "message_on_date", on: "message", columns: ["date"])
        }
        migrator.registerMigration("v2") { db in
            // How an account sends when it differs from SMTP (Microsoft accounts whose SMTP
            // AUTH is off send through Graph). No row means SMTP.
            try db.create(table: "accountTransport") { t in
                t.primaryKey("accountID", .text)
                t.column("transport", .text).notNull()
            }
        }
        migrator.registerMigration("v3") { db in
            // One row per distinct address (From, To, Cc) of each cached message, for recipient
            // autocomplete. Kept in step with `message` by `upsert` and the foreign key's cascade.
            try db.create(table: "messageAddress") { t in
                t.column("messageRowID", .integer).notNull()
                    .references("message", column: "id", onDelete: .cascade)
                // Lowercased, trimmed address: the dedupe key.
                t.column("addressKey", .text).notNull()
                t.column("address", .text).notNull()
                t.column("name", .text)
                // Name and address, case and diacritic folded, for the contains match.
                t.column("searchText", .text).notNull()
                t.column("date", .double).notNull()
            }
            try db.create(index: "messageAddress_on_message", on: "messageAddress", columns: ["messageRowID"])
            // Covers the suggestion query: grouped by address without a sort or table lookups.
            try db.create(index: "messageAddress_on_key", on: "messageAddress", columns: ["addressKey", "searchText", "date"])
            let rows = try Row.fetchCursor(db, sql: "SELECT id, fromJSON, toJSON, ccJSON, date FROM message")
            let insert = try db.makeStatement(sql: Self.insertAddressSQL)
            let decoder = JSONDecoder()
            while let row = try rows.next() {
                func addresses(_ column: String) -> [EmailAddress] {
                    let json: String = row[column]
                    return (try? decoder.decode([EmailAddress].self, from: Data(json.utf8))) ?? []
                }
                let id: Int64 = row["id"]
                let date: Double = row["date"]
                for entry in AddressRow.rows(addresses("fromJSON") + addresses("toJSON") + addresses("ccJSON")) {
                    try insert.execute(arguments: entry.arguments(messageRowID: id, date: date))
                }
            }
        }
        migrator.registerMigration("v4") { db in
            // `MessageSummary.preview`: NULL until fetched, "" for a message without text.
            try db.alter(table: "message") { t in
                t.add(column: "preview", .text)
            }
        }
        migrator.registerMigration("v5") { db in
            // Full-text search (`messageSearch`, see MailStore+Search.swift), filled from the
            // cached rows and bodies.
            try Self.createSearchIndex(db, bodiesDirectory: bodiesDirectory)
        }
        return migrator
    }

    static let insertAddressSQL = """
        INSERT INTO messageAddress (messageRowID, addressKey, address, name, searchText, date)
        VALUES (?, ?, ?, ?, ?, ?)
        """

    // MARK: - Folders

    /// Upserts the server's folder list and removes folders that are gone, with their messages
    /// and bodies. Keeps the sync state of folders that still exist.
    func replaceFolders(accountID: UUID, with folders: [MailFolder]) async throws {
        let account = accountID.uuidString
        let ordered = FolderOrdering.sorted(folders)
        let removedFiles = try await dbPool.write { db -> [String] in
            let existing = try String.fetchAll(db, sql: "SELECT path FROM folder WHERE accountID = ?", arguments: [account])
            let keep = Set(ordered.map(\.path))
            let gone = existing.filter { !keep.contains($0) }
            var files: [String] = []
            for path in gone {
                files += try String.fetchAll(
                    db,
                    sql: "SELECT bodyFile FROM message WHERE accountID = ? AND folderPath = ? AND bodyFile IS NOT NULL",
                    arguments: [account, path]
                )
                try db.execute(sql: "DELETE FROM folder WHERE accountID = ? AND path = ?", arguments: [account, path])
            }
            let upsert = try db.cachedStatement(sql: """
                INSERT INTO folder (accountID, path, displayName, delimiter, role, isSelectable, sortOrder)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(accountID, path) DO UPDATE SET
                    displayName = excluded.displayName, delimiter = excluded.delimiter, role = excluded.role,
                    isSelectable = excluded.isSelectable, sortOrder = excluded.sortOrder
                WHERE displayName IS NOT excluded.displayName OR delimiter IS NOT excluded.delimiter
                    OR role IS NOT excluded.role OR isSelectable IS NOT excluded.isSelectable
                    OR sortOrder IS NOT excluded.sortOrder
                """)
            for (index, folder) in ordered.enumerated() {
                try upsert.execute(arguments: [
                    account, folder.path, folder.displayName, folder.delimiter, folder.role.rawValue,
                    folder.isSelectable, index,
                ])
            }
            return files
        }
        removeBodyFiles(removedFiles)
    }

    func folder(accountID: UUID, path: String) async throws -> StoredFolder? {
        try await dbPool.read { db in
            try Row.fetchOne(
                db, sql: "SELECT * FROM folder WHERE accountID = ? AND path = ?",
                arguments: [accountID.uuidString, path]
            ).flatMap(StoredFolder.init(row:))
        }
    }

    func storedFolders(accountID: UUID) async throws -> [StoredFolder] {
        try await dbPool.read { db in
            try Self.fetchStoredFolders(db, accountID: accountID)
        }
    }

    /// Records a STATUS result. When UIDVALIDITY changed, the folder's cached messages and
    /// bodies are dropped and its window is cleared so the next steps resync from scratch.
    /// Returns nil if the folder is not in the store.
    func beginFolderSync(accountID: UUID, path: String, status: FolderStatus) async throws -> StoredFolder? {
        let account = accountID.uuidString
        let (folder, files) = try await dbPool.write { db -> (StoredFolder?, [String]) in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT * FROM folder WHERE accountID = ? AND path = ?", arguments: [account, path]
            ), let stored = StoredFolder(row: row) else { return (nil, []) }
            var files: [String] = []
            if let known = stored.uidValidity, known != status.uidValidity {
                files = try String.fetchAll(
                    db,
                    sql: "SELECT bodyFile FROM message WHERE accountID = ? AND folderPath = ? AND bodyFile IS NOT NULL",
                    arguments: [account, path]
                )
                try db.execute(
                    sql: "DELETE FROM message WHERE accountID = ? AND folderPath = ?", arguments: [account, path])
                try db.execute(
                    sql: "UPDATE folder SET highestSyncedUID = NULL, lowestSyncedUID = NULL WHERE accountID = ? AND path = ?",
                    arguments: [account, path]
                )
            }
            try db.execute(
                sql: """
                    UPDATE folder SET uidValidity = ?, uidNext = ?, unseenCount = ?
                    WHERE accountID = ? AND path = ?
                        AND (uidValidity IS NOT ? OR uidNext IS NOT ? OR unseenCount IS NOT ?)
                    """,
                arguments: [
                    status.uidValidity, status.uidNext, status.unseenCount, account, path,
                    status.uidValidity, status.uidNext, status.unseenCount,
                ]
            )
            let updated = try Row.fetchOne(
                db, sql: "SELECT * FROM folder WHERE accountID = ? AND path = ?", arguments: [account, path]
            ).flatMap(StoredFolder.init(row:))
            return (updated, files)
        }
        removeBodyFiles(files)
        return folder
    }

    // MARK: - Messages

    /// In one transaction: upserts `summaries`, sets the flags of cached rows in `flagUpdates`,
    /// deletes `deletedUIDs`, and moves the window bounds that are non-nil. Does nothing if the
    /// folder's UIDVALIDITY is no longer `uidValidity` (it changed while the caller was
    /// fetching). Summaries of other folders or UIDVALIDITY values are ignored.
    func applySync(
        accountID: UUID, path: String, uidValidity: UInt32,
        upserting summaries: [MessageSummary], updatingFlags flagUpdates: [UInt32: MessageFlags] = [:],
        deletingUIDs deletedUIDs: [UInt32] = [],
        highestSyncedUID: UInt32? = nil, lowestSyncedUID: UInt32? = nil
    ) async throws {
        let account = accountID.uuidString
        let candidates = summaries
            .filter { $0.accountID == accountID && $0.folderPath == path && $0.uidValidity == uidValidity }
        let files = try await dbPool.write { db -> [String] in
            let current = try Int64.fetchOne(
                db, sql: "SELECT uidValidity FROM folder WHERE accountID = ? AND path = ?", arguments: [account, path])
            guard current == Int64(uidValidity) else { return [] }

            // Messages being moved or deleted stay hidden, and flags being changed keep their
            // new value, until the server change finishes: a sync that read the server just
            // before the change must not undo it on screen.
            let changes = self.pending.withLock { $0 }
            var flagUpdates = flagUpdates
            if !changes.isEmpty {
                let prefix = "\(account)|\(path)|\(uidValidity)|"
                flagUpdates = flagUpdates.filter { changes.flags[prefix + String($0.key)] == nil }
            }
            let rows = try candidates.compactMap { summary -> MessageRowValues? in
                guard !changes.hidden.contains(summary.id) else { return nil }
                var summary = summary
                if let pinned = changes.flags[summary.id] { summary.flags = pinned.flags }
                return try MessageRowValues(summary)
            }

            try Self.upsert(rows, in: db)

            if !flagUpdates.isEmpty {
                let update = try db.cachedStatement(sql: """
                    UPDATE message SET flags = ?
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ? AND flags IS NOT ?
                    """)
                for (uid, flags) in flagUpdates.sorted(by: { $0.key < $1.key }) {
                    try update.execute(arguments: [flags.rawValue, account, path, uidValidity, uid, flags.rawValue])
                }
            }

            var files: [String] = []
            if !deletedUIDs.isEmpty {
                let select = try db.cachedStatement(sql: """
                    SELECT bodyFile FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ? AND bodyFile IS NOT NULL
                    """)
                let delete = try db.cachedStatement(sql: """
                    DELETE FROM message WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?
                    """)
                for uid in deletedUIDs {
                    let arguments: StatementArguments = [account, path, uidValidity, uid]
                    if let file = try String.fetchOne(select, arguments: arguments) { files.append(file) }
                    try delete.execute(arguments: arguments)
                }
            }
            if let highestSyncedUID {
                try db.execute(
                    sql: "UPDATE folder SET highestSyncedUID = ? WHERE accountID = ? AND path = ?",
                    arguments: [highestSyncedUID, account, path])
            }
            if let lowestSyncedUID {
                try db.execute(
                    sql: "UPDATE folder SET lowestSyncedUID = ? WHERE accountID = ? AND path = ?",
                    arguments: [lowestSyncedUID, account, path])
            }
            return files
        }
        removeBodyFiles(files)
    }

    /// Cached UIDs of a folder within `range`, ascending.
    func cachedUIDs(accountID: UUID, path: String, uidValidity: UInt32, in range: ClosedRange<UInt32>) async throws -> [UInt32] {
        try await dbPool.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    SELECT uid FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid BETWEEN ? AND ?
                    ORDER BY uid
                    """,
                arguments: [accountID.uuidString, path, uidValidity, range.lowerBound, range.upperBound]
            ).map { UInt32(truncatingIfNeeded: $0) }
        }
    }

    /// Cached UIDs of a folder within `range` with their stored flags.
    func cachedFlags(
        accountID: UUID, path: String, uidValidity: UInt32, in range: ClosedRange<UInt32>
    ) async throws -> [UInt32: MessageFlags] {
        try await dbPool.read { db in
            var result: [UInt32: MessageFlags] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT uid, flags FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid BETWEEN ? AND ?
                    """,
                arguments: [accountID.uuidString, path, uidValidity, range.lowerBound, range.upperBound]
            )
            while let row = try rows.next() {
                let uid: Int64 = row["uid"]
                result[UInt32(truncatingIfNeeded: uid)] = MessageFlags(rawValue: row["flags"])
            }
            return result
        }
    }

    /// Cached UIDs of a folder whose preview was never fetched (NULL), newest first, at most
    /// `limit`. With `among`, only those UIDs are considered.
    func uidsLackingPreview(
        accountID: UUID, path: String, uidValidity: UInt32, among uids: [UInt32]? = nil, limit: Int
    ) async throws -> [UInt32] {
        try await dbPool.read { db in
            var sql = """
                SELECT uid FROM message
                WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND preview IS NULL
                """
            var arguments: StatementArguments = [accountID.uuidString, path, uidValidity]
            if let uids {
                guard !uids.isEmpty else { return [] }
                sql += " AND uid IN (SELECT value FROM json_each(?))"
                arguments += [String(decoding: try JSONEncoder().encode(uids), as: UTF8.self)]
            }
            sql += " ORDER BY date DESC, uid DESC LIMIT ?"
            arguments += [max(limit, 0)]
            return try Int64.fetchAll(db, sql: sql, arguments: arguments).map { UInt32(truncatingIfNeeded: $0) }
        }
    }

    /// Stores fetched previews on the rows that have none yet. Rows of another UIDVALIDITY or
    /// that are gone are skipped.
    func storePreviews(accountID: UUID, path: String, uidValidity: UInt32, _ previews: [UInt32: String]) async throws {
        guard !previews.isEmpty else { return }
        try await dbPool.write { db in
            let update = try db.cachedStatement(sql: """
                UPDATE message SET preview = ?
                WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ? AND preview IS NULL
                """)
            for (uid, preview) in previews.sorted(by: { $0.key < $1.key }) {
                try update.execute(arguments: [preview, accountID.uuidString, path, uidValidity, uid])
            }
        }
    }

    /// Stores the preview computed from a downloaded message when the row has none, or only
    /// an empty one (a partial fetch can come up empty where the whole message does not).
    func storePreview(_ preview: String, for message: MessageSummary) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                    UPDATE message SET preview = ?
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?
                        AND (preview IS NULL OR (preview = '' AND ? != ''))
                    """,
                arguments: [preview, message.accountID.uuidString, message.folderPath, message.uidValidity, message.uid, preview]
            )
        }
    }

    /// How many cached messages of a folder lack \Seen.
    func cachedUnseenCount(accountID: UUID, path: String, uidValidity: UInt32) async throws -> Int {
        try await dbPool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND (flags & ?) = 0
                    """,
                arguments: [accountID.uuidString, path, uidValidity, MessageFlags.seen.rawValue]
            ) ?? 0
        }
    }

    func messageCount(accountID: UUID? = nil) async throws -> Int {
        try await dbPool.read { db in
            if let accountID {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE accountID = ?", arguments: [accountID.uuidString]) ?? 0
            } else {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? 0
            }
        }
    }

    // MARK: - Accounts

    /// Account IDs that have any cached data.
    func accountIDsWithData() async throws -> Set<UUID> {
        try await dbPool.read { db in
            let ids = try String.fetchAll(db, sql: "SELECT DISTINCT accountID FROM folder")
            return Set(ids.compactMap(UUID.init(uuidString:)))
        }
    }

    /// Removes every folder, message and body of an account.
    func purgeAccount(_ accountID: UUID) async throws {
        let account = accountID.uuidString
        let files = try await dbPool.write { db -> [String] in
            let files = try String.fetchAll(
                db, sql: "SELECT bodyFile FROM message WHERE accountID = ? AND bodyFile IS NOT NULL", arguments: [account])
            try db.execute(sql: "DELETE FROM message WHERE accountID = ?", arguments: [account])
            try db.execute(sql: "DELETE FROM folder WHERE accountID = ?", arguments: [account])
            try db.execute(sql: "DELETE FROM accountTransport WHERE accountID = ?", arguments: [account])
            return files
        }
        removeBodyFiles(files)
    }

    // MARK: - Bodies

    /// The cached raw message, or nil if it was never downloaded (or its file is missing).
    func rawBody(for message: MessageSummary) async throws -> Data? {
        let file = try await dbPool.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT bodyFile FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?
                    """,
                arguments: [message.accountID.uuidString, message.folderPath, message.uidValidity, message.uid]
            )
        }
        guard let file else { return nil }
        return try? await Self.readFile(bodiesDirectory.appending(path: file, directoryHint: .notDirectory))
    }

    /// Stores the raw message as a file, links it to its row and indexes its text for search.
    /// If the row is gone (deleted meanwhile), the file is removed again.
    func storeRawBody(_ data: Data, for message: MessageSummary) async throws {
        let file = Self.bodyFileName(for: message)
        let url = bodiesDirectory.appending(path: file, directoryHint: .notDirectory)
        try await Self.writeFile(data, to: url)
        let text = await Self.searchableBody(data)
        let linked = try await dbPool.write { db -> Bool in
            try db.execute(
                sql: """
                    UPDATE message SET bodyFile = ?
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?
                    """,
                arguments: [file, message.accountID.uuidString, message.folderPath, message.uidValidity, message.uid]
            )
            guard db.changesCount > 0 else { return false }
            try Self.indexBody(text, of: message, in: db)
            return true
        }
        if !linked { removeBodyFiles([file]) }
    }

    func bodyFileNames() throws -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: bodiesDirectory.path(percentEncoded: false))) ?? []
        return Set(names)
    }

    static func bodyFileName(for message: MessageSummary) -> String {
        let digest = SHA256.hash(data: Data(message.id.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".eml"
    }

    func removeBodyFiles(_ names: [String]) {
        for name in names {
            try? FileManager.default.removeItem(at: bodiesDirectory.appending(path: name, directoryHint: .notDirectory))
        }
    }

    /// Deletes body files no message row refers to (left over from a crash between a delete's
    /// commit and the file removal, or between a body write and its row update).
    private func sweepOrphanBodies() throws {
        let onDisk = try bodyFileNames()
        guard !onDisk.isEmpty else { return }
        let referenced = try dbPool.read { db in
            Set(try String.fetchAll(db, sql: "SELECT bodyFile FROM message WHERE bodyFile IS NOT NULL"))
        }
        removeBodyFiles(Array(onDisk.subtracting(referenced)))
    }

    @concurrent private static func readFile(_ url: URL) async throws -> Data {
        try Data(contentsOf: url)
    }

    @concurrent private static func writeFile(_ data: Data, to url: URL) async throws {
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Queries shared with the library

    static func fetchStoredFolders(_ db: Database, accountID: UUID) throws -> [StoredFolder] {
        try Row.fetchAll(
            db, sql: "SELECT * FROM folder WHERE accountID = ? ORDER BY sortOrder, path",
            arguments: [accountID.uuidString]
        ).compactMap(StoredFolder.init(row:))
    }

    static func fetchFolders(_ db: Database, accountID: UUID) throws -> [MailFolder] {
        try fetchStoredFolders(db, accountID: accountID).map(\.folder)
    }

    static func fetchUnseenCounts(_ db: Database) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT accountID, path, unseenCount FROM folder") {
            let account: String = row["accountID"]
            let path: String = row["path"]
            counts["\(account)|\(path)"] = row["unseenCount"]
        }
        return counts
    }

    static func fetchMessages(_ db: Database, accountID: UUID, path: String, limit: Int) throws -> [MessageSummary] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT * FROM message WHERE accountID = ? AND folderPath = ?
                ORDER BY date DESC, uid DESC LIMIT ?
                """,
            arguments: [accountID.uuidString, path, max(limit, 0)]
        ).compactMap(Self.summary(from:))
    }

    static func fetchMessages(_ db: Database, role: FolderRole, limit: Int) throws -> [MessageSummary] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT message.* FROM message
                JOIN folder ON folder.accountID = message.accountID AND folder.path = message.folderPath
                WHERE folder.role = ?
                ORDER BY message.date DESC, message.accountID, message.uid DESC LIMIT ?
                """,
            arguments: [role.rawValue, max(limit, 0)]
        ).compactMap(Self.summary(from:))
    }

    // MARK: - Row mapping

    static func upsert(_ rows: [MessageRowValues], in db: Database) throws {
        guard !rows.isEmpty else { return }
        let statement = try db.cachedStatement(sql: """
            INSERT INTO message (
                accountID, folderPath, uidValidity, uid, messageID, subject, fromJSON, toJSON, ccJSON,
                date, flags, size, hasAttachments, preview
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(accountID, folderPath, uidValidity, uid) DO UPDATE SET
                messageID = excluded.messageID, subject = excluded.subject, fromJSON = excluded.fromJSON,
                toJSON = excluded.toJSON, ccJSON = excluded.ccJSON, date = excluded.date,
                flags = excluded.flags, size = excluded.size, hasAttachments = excluded.hasAttachments,
                preview = COALESCE(excluded.preview, preview)
            WHERE messageID IS NOT excluded.messageID OR subject IS NOT excluded.subject
                OR fromJSON IS NOT excluded.fromJSON OR toJSON IS NOT excluded.toJSON
                OR ccJSON IS NOT excluded.ccJSON OR date IS NOT excluded.date OR flags IS NOT excluded.flags
                OR size IS NOT excluded.size OR hasAttachments IS NOT excluded.hasAttachments
                OR (excluded.preview IS NOT NULL AND preview IS NOT excluded.preview)
            RETURNING id
            """)
        let clearAddresses = try db.cachedStatement(sql: "DELETE FROM messageAddress WHERE messageRowID = ?")
        let insertAddress = try db.cachedStatement(sql: insertAddressSQL)
        for row in rows {
            // A row comes back only when the message was inserted or changed; its addresses
            // are then rewritten.
            guard let id = try Int64.fetchOne(statement, arguments: row.arguments) else { continue }
            try clearAddresses.execute(arguments: [id])
            for entry in row.addresses {
                try insertAddress.execute(arguments: entry.arguments(messageRowID: id, date: row.date))
            }
        }
    }

    // MARK: - Address suggestions

    /// Addresses whose name or address contains `query` (case and diacritic insensitive),
    /// one per lowercased address with its most used display name, ranked by how many cached
    /// messages carry them, then by the newest such message. Addresses in `lastAddresses`
    /// (the user's own) come after all others.
    static func fetchAddressSuggestions(
        _ db: Database, matching query: String, limit: Int, lastAddresses: Set<String>
    ) throws -> [EmailAddress] {
        let needle = AddressRow.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard limit > 0 else { return [] }
        // The best `limit` addresses, plus room for the user's own ones (which move to the end),
        // ranked in SQL over the covering index; names and spellings only for those.
        let keys = try String.fetchAll(
            db,
            sql: """
                SELECT addressKey FROM messageAddress INDEXED BY messageAddress_on_key
                WHERE instr(searchText, ?) > 0
                GROUP BY addressKey ORDER BY COUNT(*) DESC, MAX(date) DESC, addressKey LIMIT ?
                """,
            arguments: [needle, limit + lastAddresses.count]
        )
        guard !keys.isEmpty else { return [] }
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT addressKey, address, name, COUNT(*) AS uses, MAX(date) AS lastUsed
                FROM messageAddress WHERE addressKey IN (\(databaseQuestionMarks(count: keys.count)))
                GROUP BY addressKey, address, name
                """,
            arguments: StatementArguments(keys)
        )
        struct Usage {
            var uses = 0
            var lastUsed = -Double.infinity

            mutating func add(_ uses: Int, _ lastUsed: Double) {
                self.uses += uses
                self.lastUsed = max(self.lastUsed, lastUsed)
            }

            /// More used first, then more recent.
            func beats(_ other: Usage) -> Bool {
                uses != other.uses ? uses > other.uses : lastUsed > other.lastUsed
            }
        }
        struct Candidate {
            var total = Usage()
            var names: [String: Usage] = [:]
            var spellings: [String: Usage] = [:]
        }
        var candidates: [String: Candidate] = [:]
        while let row = try rows.next() {
            let key: String = row["addressKey"]
            let address: String = row["address"]
            let name: String? = row["name"]
            let uses: Int = row["uses"]
            let lastUsed: Double = row["lastUsed"]
            candidates[key, default: Candidate()].total.add(uses, lastUsed)
            candidates[key, default: Candidate()].spellings[address, default: Usage()].add(uses, lastUsed)
            if let name, !name.isEmpty {
                candidates[key, default: Candidate()].names[name, default: Usage()].add(uses, lastUsed)
            }
        }
        func best(_ usages: [String: Usage]) -> String? {
            usages.min { lhs, rhs in lhs.value.beats(rhs.value) || (!rhs.value.beats(lhs.value) && lhs.key < rhs.key) }?.key
        }
        let ranked = candidates.sorted { lhs, rhs in
            let (leftOwn, rightOwn) = (lastAddresses.contains(lhs.key), lastAddresses.contains(rhs.key))
            if leftOwn != rightOwn { return !leftOwn }
            if lhs.value.total.beats(rhs.value.total) { return true }
            if rhs.value.total.beats(lhs.value.total) { return false }
            return lhs.key < rhs.key
        }
        return ranked.prefix(limit).map { key, candidate in
            EmailAddress(name: best(candidate.names), address: best(candidate.spellings) ?? key)
        }
    }

    static func summary(from row: Row) -> MessageSummary? {
        guard let accountID = UUID(uuidString: row["accountID"]) else { return nil }
        let decoder = JSONDecoder()
        func addresses(_ column: String) -> [EmailAddress] {
            let json: String = row[column]
            return (try? decoder.decode([EmailAddress].self, from: Data(json.utf8))) ?? []
        }
        let uidValidity: Int64 = row["uidValidity"]
        let uid: Int64 = row["uid"]
        let date: Double = row["date"]
        return MessageSummary(
            accountID: accountID,
            folderPath: row["folderPath"],
            uidValidity: UInt32(truncatingIfNeeded: uidValidity),
            uid: UInt32(truncatingIfNeeded: uid),
            messageID: row["messageID"],
            subject: row["subject"],
            from: addresses("fromJSON"),
            to: addresses("toJSON"),
            cc: addresses("ccJSON"),
            date: Date(timeIntervalSince1970: date),
            flags: MessageFlags(rawValue: row["flags"]),
            size: row["size"],
            hasAttachments: row["hasAttachments"],
            preview: row["preview"]
        )
    }
}

/// A folder row with its sync state.
struct StoredFolder: Sendable, Hashable {
    var folder: MailFolder
    var uidValidity: UInt32?
    var uidNext: UInt32?
    var highestSyncedUID: UInt32?
    var lowestSyncedUID: UInt32?
    var unseenCount: Int
    var sortOrder: Int

    init?(row: Row) {
        guard let accountID = UUID(uuidString: row["accountID"]) else { return nil }
        let roleName: String = row["role"]
        folder = MailFolder(
            accountID: accountID,
            path: row["path"],
            displayName: row["displayName"],
            delimiter: row["delimiter"],
            role: FolderRole(rawValue: roleName) ?? .none,
            isSelectable: row["isSelectable"]
        )
        func uid(_ column: String) -> UInt32? {
            (row[column] as Int64?).map { UInt32(truncatingIfNeeded: $0) }
        }
        uidValidity = uid("uidValidity")
        uidNext = uid("uidNext")
        highestSyncedUID = uid("highestSyncedUID")
        lowestSyncedUID = uid("lowestSyncedUID")
        unseenCount = row["unseenCount"]
        sortOrder = row["sortOrder"]
    }
}

/// Column values of one message row, encoded before entering the write closure.
struct MessageRowValues: Sendable {
    var arguments: StatementArguments
    var addresses: [AddressRow]
    var date: Double

    init(_ summary: MessageSummary) throws {
        addresses = AddressRow.rows(summary.from + summary.to + summary.cc)
        date = summary.date.timeIntervalSince1970
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func json(_ addresses: [EmailAddress]) throws -> String {
            String(decoding: try encoder.encode(addresses), as: UTF8.self)
        }
        arguments = [
            summary.accountID.uuidString, summary.folderPath, summary.uidValidity, summary.uid,
            summary.messageID, summary.subject, try json(summary.from), try json(summary.to), try json(summary.cc),
            summary.date.timeIntervalSince1970, summary.flags.rawValue, summary.size, summary.hasAttachments,
            summary.preview,
        ]
    }
}

/// One `messageAddress` row of a message.
struct AddressRow: Sendable, Hashable {
    var key: String
    var address: String
    var name: String?
    var searchText: String

    /// The distinct addresses of a message (first occurrence wins), skipping empty ones.
    static func rows(_ addresses: [EmailAddress]) -> [AddressRow] {
        var seen = Set<String>()
        var result: [AddressRow] = []
        for entry in addresses {
            let address = entry.address.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = address.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            let name = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let usableName = name?.isEmpty == false && name?.lowercased() != key ? name : nil
            result.append(AddressRow(
                key: key, address: address, name: usableName,
                searchText: fold((usableName.map { $0 + " " } ?? "") + address)
            ))
        }
        return result
    }

    /// Case and diacritic folded, so "muller" finds "Müller".
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    func arguments(messageRowID: Int64, date: Double) -> StatementArguments {
        [messageRowID, key, address, name, searchText, date]
    }
}

/// Display and sync order: Inbox, then role folders, then the rest by path.
enum FolderOrdering {
    static func rank(_ role: FolderRole) -> Int {
        switch role {
        case .inbox: 0
        case .drafts: 1
        case .sent: 2
        case .archive: 3
        case .flagged: 4
        case .important: 5
        case .all: 6
        case .junk: 7
        case .trash: 8
        case .none: 9
        }
    }

    static func sorted(_ folders: [MailFolder]) -> [MailFolder] {
        folders.sorted { lhs, rhs in
            let (left, right) = (rank(lhs.role), rank(rhs.role))
            if left != right { return left < right }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }
}
