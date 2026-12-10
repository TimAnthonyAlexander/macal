import Foundation
import GRDB
import MacalCore

/// Optimistic changes in flight. Keys are `MessageSummary.id`.
struct PendingChanges: Sendable {
    /// Messages removed from their folder while the server moves or deletes them.
    var hidden: Set<String> = []
    /// Flags set locally while the server stores them. The token identifies the change that
    /// owns the value, so an older change finishing never clears a newer one.
    var flags: [String: (flags: MessageFlags, token: UInt64)] = [:]
    var nextToken: UInt64 = 0
    /// Message-IDs of messages Macal moved or deleted, with when. A moved message shows up
    /// again in its destination, and that arrival is not new mail.
    var removedMessageIDs: [String: Date] = [:]

    var isEmpty: Bool { hidden.isEmpty && flags.isEmpty }
}

/// The local side of a flag change, kept to finish or undo it.
struct FlagChangeRecord: Sendable {
    var token: UInt64
    /// The cached rows as they were before the change.
    var previous: [MessageSummary]
}

/// A cached message taken out of its folder by an optimistic move or delete.
struct RemovedMessage: Sendable, Hashable {
    var summary: MessageSummary
    var bodyFile: String?
}

/// How an account sends mail when it is not plain SMTP.
enum SendTransport: String, Sendable {
    case microsoftGraph = "graph"
}

extension MailStore {
    // MARK: - Flags

    /// Applies `change` to the cached rows of `messages` and pins the new flags against sync
    /// until `finishFlagChange`. Messages that are not cached (under their UIDVALIDITY) are
    /// skipped. Adjusts the folders' unseen counts.
    func beginFlagChange(_ change: FlagChange, of messages: [MessageSummary]) async throws -> FlagChangeRecord {
        return try await dbPool.write { db in
            let token = self.pending.withLock { state -> UInt64 in
                state.nextToken += 1
                return state.nextToken
            }
            var previous: [MessageSummary] = []
            var unseenDelta: [FolderKey: Int] = [:]
            var pinned: [String: MessageFlags] = [:]
            for message in messages {
                guard let row = try Self.fetchRow(db, message), let current = Self.summary(from: row) else { continue }
                let updated = Self.applying(change, to: current.flags)
                if updated != current.flags {
                    try Self.setFlags(updated, of: current, in: db)
                    unseenDelta[FolderKey(current), default: 0] += Self.unseenDelta(from: current.flags, to: updated)
                }
                previous.append(current)
                pinned[current.id] = updated
            }
            try Self.adjustUnseen(unseenDelta, in: db)
            self.pending.withLock { state in
                for (key, flags) in pinned { state.flags[key] = (flags, token) }
            }
            return FlagChangeRecord(token: token, previous: previous)
        }
    }

    /// Ends a flag change. On failure, rows whose pinned value still belongs to this change
    /// get their previous flags back.
    func finishFlagChange(_ record: FlagChangeRecord, succeeded: Bool) async throws {
        try await dbPool.write { db in
            var unseenDelta: [FolderKey: Int] = [:]
            for old in record.previous {
                let owned = self.pending.withLock { state -> Bool in
                    guard state.flags[old.id]?.token == record.token else { return false }
                    state.flags[old.id] = nil
                    return true
                }
                guard owned, !succeeded else { continue }
                guard let row = try Self.fetchRow(db, old), let current = Self.summary(from: row) else { continue }
                if current.flags != old.flags {
                    try Self.setFlags(old.flags, of: current, in: db)
                    unseenDelta[FolderKey(current), default: 0] += Self.unseenDelta(from: current.flags, to: old.flags)
                }
            }
            try Self.adjustUnseen(unseenDelta, in: db)
        }
    }

    // MARK: - Removal

    /// Deletes the cached rows of `messages` and hides them from sync until `finishRemoval`.
    /// Body files stay on disk so a failed change can be undone. Messages that are not cached
    /// are skipped. Adjusts the folders' unseen counts.
    func beginRemoval(of messages: [MessageSummary]) async throws -> [RemovedMessage] {
        return try await dbPool.write { db in
            var removed: [RemovedMessage] = []
            var unseenDelta: [FolderKey: Int] = [:]
            for message in messages {
                guard let row = try Self.fetchRow(db, message), let current = Self.summary(from: row) else { continue }
                try db.execute(
                    sql: "DELETE FROM message WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?",
                    arguments: Self.keyArguments(current)
                )
                if !current.flags.contains(.seen) { unseenDelta[FolderKey(current), default: 0] -= 1 }
                removed.append(RemovedMessage(summary: current, bodyFile: row["bodyFile"]))
            }
            try Self.adjustUnseen(unseenDelta, in: db)
            let now = Date()
            self.pending.withLock { state in
                state.removedMessageIDs = state.removedMessageIDs.filter {
                    now.timeIntervalSince($0.value) < Self.movedMessageMemory
                }
                for message in removed {
                    state.hidden.insert(message.summary.id)
                    if let id = message.summary.messageID { state.removedMessageIDs[id] = now }
                }
            }
            return removed
        }
    }

    /// How long a moved message's Message-ID is remembered by `wasRecentlyMoved`.
    static let movedMessageMemory: TimeInterval = 15 * 60

    /// Whether Macal moved or deleted a message with this Message-ID in the last
    /// `movedMessageMemory`, so finding it in another folder is not new mail.
    func wasRecentlyMoved(messageID: String?) -> Bool {
        guard let messageID else { return false }
        return pending.withLock { state in
            state.removedMessageIDs[messageID].map { Date().timeIntervalSince($0) < Self.movedMessageMemory } ?? false
        }
    }

    /// Ends a removal. On success the body files are deleted; on failure the rows come back
    /// (with their bodies) if their folder still has the same UIDVALIDITY.
    func finishRemoval(_ removed: [RemovedMessage], succeeded: Bool) async throws {
        guard !removed.isEmpty else { return }
        if succeeded {
            try await dbPool.write { _ in
                self.pending.withLock { state in
                    for message in removed { state.hidden.remove(message.summary.id) }
                }
            }
            removeBodyFiles(removed.compactMap(\.bodyFile))
            return
        }
        let rows = try removed.map { ($0, try MessageRowValues($0.summary)) }
        let orphaned = try await dbPool.write { db -> [String] in
            self.pending.withLock { state in
                for message in removed { state.hidden.remove(message.summary.id) }
            }
            var orphaned: [String] = []
            var unseenDelta: [FolderKey: Int] = [:]
            for (message, values) in rows {
                let summary = message.summary
                let folderValidity = try Int64.fetchOne(
                    db, sql: "SELECT uidValidity FROM folder WHERE accountID = ? AND path = ?",
                    arguments: [summary.accountID.uuidString, summary.folderPath]
                )
                guard folderValidity == Int64(summary.uidValidity) else {
                    if let file = message.bodyFile { orphaned.append(file) }
                    continue
                }
                let existed = try Self.fetchRow(db, summary) != nil
                try Self.upsert([values], in: db)
                if let file = message.bodyFile {
                    try db.execute(
                        sql: """
                            UPDATE message SET bodyFile = ?
                            WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?
                            """,
                        arguments: [file] + Self.keyArguments(summary)
                    )
                }
                if !existed, !summary.flags.contains(.seen) { unseenDelta[FolderKey(summary), default: 0] += 1 }
            }
            try Self.adjustUnseen(unseenDelta, in: db)
            return orphaned
        }
        removeBodyFiles(orphaned)
    }

    // MARK: - Send transport

    func sendTransport(accountID: UUID) async throws -> SendTransport? {
        try await dbPool.read { db in
            try String.fetchOne(
                db, sql: "SELECT transport FROM accountTransport WHERE accountID = ?", arguments: [accountID.uuidString]
            ).flatMap(SendTransport.init(rawValue:))
        }
    }

    func setSendTransport(_ transport: SendTransport, accountID: UUID) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO accountTransport (accountID, transport) VALUES (?, ?)
                    ON CONFLICT(accountID) DO UPDATE SET transport = excluded.transport
                    """,
                arguments: [accountID.uuidString, transport.rawValue]
            )
        }
    }

    // MARK: - Helpers

    private static func keyArguments(_ message: MessageSummary) -> StatementArguments {
        [message.accountID.uuidString, message.folderPath, message.uidValidity, message.uid]
    }

    private static func fetchRow(_ db: Database, _ message: MessageSummary) throws -> Row? {
        try Row.fetchOne(
            db,
            sql: "SELECT * FROM message WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?",
            arguments: keyArguments(message)
        )
    }

    private static func setFlags(_ flags: MessageFlags, of message: MessageSummary, in db: Database) throws {
        try db.execute(
            sql: "UPDATE message SET flags = ? WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?",
            arguments: [flags.rawValue] + keyArguments(message)
        )
    }

    static func applying(_ change: FlagChange, to flags: MessageFlags) -> MessageFlags {
        switch change {
        case .add(let added): flags.union(added)
        case .remove(let removed): flags.subtracting(removed)
        }
    }

    private static func unseenDelta(from old: MessageFlags, to new: MessageFlags) -> Int {
        switch (old.contains(.seen), new.contains(.seen)) {
        case (true, false): 1
        case (false, true): -1
        default: 0
        }
    }

    /// Unseen counts come from STATUS on every sync; this only keeps them right in between.
    private static func adjustUnseen(_ deltas: [FolderKey: Int], in db: Database) throws {
        for (folder, delta) in deltas where delta != 0 {
            try db.execute(
                sql: "UPDATE folder SET unseenCount = MAX(unseenCount + ?, 0) WHERE accountID = ? AND path = ?",
                arguments: [delta, folder.accountID.uuidString, folder.path]
            )
        }
    }
}

private struct FolderKey: Hashable {
    var accountID: UUID
    var path: String

    init(_ message: MessageSummary) {
        accountID = message.accountID
        path = message.folderPath
    }
}
