import Foundation
import GRDB
import MacalCore
import MacalMIME

// The full-text index: one `messageSearch` row per `message` row, sharing its rowid.
//
// Subject, sender and recipient names and addresses and the preview are kept in step by
// triggers on `message`, so every path that inserts, changes or deletes a row (`upsert`,
// `storePreviews`, `storePreview`, explicit deletes and the folder foreign key's cascade)
// updates the index in the same transaction. The body column is written by `storeRawBody`
// (text from `MIMEParser`, HTML through `HTMLText`). It is NULL until the body was indexed;
// `indexMissingBodies` catches rows that got their body file back without the text (an undone
// move restores the row through `upsert`).
extension MailStore {
    // MARK: - Schema

    /// Creates the index and its triggers and fills it from the cached rows and, when
    /// `bodiesDirectory` is given, from the downloaded bodies.
    static func createSearchIndex(_ db: Database, bodiesDirectory: URL?) throws {
        // `remove_diacritics 2` folds "ü" to "u" also in decomposed text; the prefix indexes make
        // two- and three-character prefix queries ("Mü", "Mül") index lookups.
        try db.execute(sql: """
            CREATE VIRTUAL TABLE messageSearch USING fts5(
                subject, senders, recipients, preview, body,
                tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3'
            );
            CREATE TRIGGER messageSearch_afterInsert AFTER INSERT ON message BEGIN
                INSERT INTO messageSearch (rowid, subject, senders, recipients, preview)
                VALUES (NEW.id, NEW.subject, \(sendersSQL("NEW")), \(recipientsSQL("NEW")), NEW.preview);
            END;
            CREATE TRIGGER messageSearch_afterUpdate AFTER UPDATE OF subject, fromJSON, toJSON, ccJSON, preview ON message BEGIN
                UPDATE messageSearch SET
                    subject = NEW.subject, senders = \(sendersSQL("NEW")), recipients = \(recipientsSQL("NEW")),
                    preview = NEW.preview
                WHERE rowid = NEW.id;
            END;
            CREATE TRIGGER messageSearch_afterDelete AFTER DELETE ON message BEGIN
                DELETE FROM messageSearch WHERE rowid = OLD.id;
            END;
            INSERT INTO messageSearch (rowid, subject, senders, recipients, preview)
                SELECT id, subject, \(sendersSQL("message")), \(recipientsSQL("message")), preview FROM message;
            """)
        guard let bodiesDirectory else { return }
        let rows = try Row.fetchAll(db, sql: "SELECT id, bodyFile FROM message WHERE bodyFile IS NOT NULL")
        let update = try db.makeStatement(sql: "UPDATE messageSearch SET body = ? WHERE rowid = ?")
        for row in rows {
            let id: Int64 = row["id"]
            let file: String = row["bodyFile"]
            guard let raw = try? Data(contentsOf: bodiesDirectory.appending(path: file, directoryHint: .notDirectory))
            else { continue }
            try update.execute(arguments: [SearchableText.body(ofRaw: raw), id])
        }
    }

    /// "name address name address …" of the From addresses of `row` ("NEW" or a table name).
    private static func sendersSQL(_ row: String) -> String {
        addressTextSQL("\(row).fromJSON")
    }

    /// The same for To and Cc.
    private static func recipientsSQL(_ row: String) -> String {
        "\(addressTextSQL("\(row).toJSON")) || ' ' || \(addressTextSQL("\(row).ccJSON"))"
    }

    private static func addressTextSQL(_ column: String) -> String {
        """
        COALESCE((SELECT group_concat(
            COALESCE(json_extract(value, '$.name'), '') || ' ' || COALESCE(json_extract(value, '$.address'), ''), ' ')
            FROM json_each(\(column))), '')
        """
    }

    // MARK: - Bodies

    @concurrent static func searchableBody(_ raw: Data) async -> String {
        SearchableText.body(ofRaw: raw)
    }

    /// Writes the body text of `message`'s row into the index.
    static func indexBody(_ text: String, of message: MessageSummary, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE messageSearch SET body = ?
                WHERE rowid = (SELECT id FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid = ?)
                """,
            arguments: [text, message.accountID.uuidString, message.folderPath, message.uidValidity, message.uid]
        )
    }

    /// Indexes the bodies of rows that have a body file but no indexed body text, at most
    /// `limit`. Returns how many were indexed.
    @discardableResult
    func indexMissingBodies(limit: Int = 200) async throws -> Int {
        let rows = try await dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT message.id, message.bodyFile FROM message
                    JOIN messageSearch ON messageSearch.rowid = message.id
                    WHERE message.bodyFile IS NOT NULL AND messageSearch.body IS NULL
                    LIMIT ?
                    """,
                arguments: [max(limit, 0)]
            ).map { (id: $0["id"] as Int64, file: $0["bodyFile"] as String) }
        }
        var indexed = 0
        for row in rows {
            try Task.checkCancellation()
            let url = bodiesDirectory.appending(path: row.file, directoryHint: .notDirectory)
            guard let raw = try? await Self.readBody(url) else { continue }
            let text = await Self.searchableBody(raw)
            try await dbPool.write { db in
                try db.execute(
                    sql: """
                        UPDATE messageSearch SET body = ?
                        WHERE rowid = ? AND body IS NULL
                            AND EXISTS (SELECT 1 FROM message WHERE id = ? AND bodyFile = ?)
                        """,
                    arguments: [text, row.id, row.id, row.file]
                )
            }
            indexed += 1
        }
        return indexed
    }

    @concurrent private static func readBody(_ url: URL) async throws -> Data {
        try Data(contentsOf: url)
    }

    /// Cached messages of the folders' cached windows (`lowestSyncedUID…highestSyncedUID`)
    /// without a downloaded body: per folder in display order, its newest `perFolder`.
    func messagesLackingBody(accountID: UUID, perFolder: Int) async throws -> [MessageSummary] {
        try await dbPool.read { db in
            var result: [MessageSummary] = []
            for folder in try Self.fetchStoredFolders(db, accountID: accountID) where folder.folder.isSelectable {
                guard let uidValidity = folder.uidValidity, let low = folder.lowestSyncedUID,
                      let high = folder.highestSyncedUID, low <= high
                else { continue }
                // The window's newest `perFolder` rows, then those of them without a body.
                result += try Row.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM (
                            SELECT * FROM message
                            WHERE accountID = ? AND folderPath = ? AND uidValidity = ? AND uid BETWEEN ? AND ?
                            ORDER BY date DESC, uid DESC LIMIT ?
                        ) WHERE bodyFile IS NULL
                        ORDER BY date DESC, uid DESC
                        """,
                    arguments: [accountID.uuidString, folder.folder.path, uidValidity, low, high, max(perFolder, 0)]
                ).compactMap(Self.summary(from:))
            }
            return result
        }
    }

    // MARK: - Server search support

    /// The cached rows among `uids` of a folder under `uidValidity`, newest first.
    func cachedSummaries(accountID: UUID, path: String, uidValidity: UInt32, uids: [UInt32]) async throws -> [MessageSummary] {
        guard !uids.isEmpty else { return [] }
        let list = String(decoding: try JSONEncoder().encode(uids), as: UTF8.self)
        return try await dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM message
                    WHERE accountID = ? AND folderPath = ? AND uidValidity = ?
                        AND uid IN (SELECT value FROM json_each(?))
                    ORDER BY date DESC, uid DESC
                    """,
                arguments: [accountID.uuidString, path, uidValidity, list]
            ).compactMap(Self.summary(from:))
        }
    }

    // MARK: - Local search

    static func fetchSearch(
        _ db: Database, query: ParsedSearchQuery, scope: SearchScope, limit: Int, calendar: Calendar
    ) throws -> [MessageSummary] {
        guard let statement = SearchStatement(query: query, scope: scope, limit: limit, calendar: calendar) else {
            return []
        }
        return try Row.fetchAll(db, sql: statement.sql, arguments: statement.arguments).compactMap(Self.summary(from:))
    }
}

/// The SQL of a local search. Pure: built from the parsed query without touching the database.
struct SearchStatement {
    var sql: String
    var arguments: StatementArguments

    /// bm25 weights of subject, senders, recipients, preview and body: a hit in the subject
    /// counts most, then the sender.
    static let rankWeights = "10.0, 5.0, 3.0, 1.0, 1.0"

    /// Nil when the query has nothing to match or filter by, or the scope's folder ID is invalid.
    init?(query: ParsedSearchQuery, scope: SearchScope, limit: Int, calendar: Calendar) {
        var conditions: [String] = []
        var arguments: StatementArguments = []
        let match = FTSExpression.match(for: query)
        if let match {
            conditions.append("messageSearch MATCH ?")
            arguments += [match]
        }
        var join = ""
        switch scope {
        case .role(let role):
            join = "JOIN folder ON folder.accountID = message.accountID AND folder.path = message.folderPath"
            conditions.append("folder.role = ?")
            arguments += [role.rawValue]
        case .folder(let id):
            guard let (accountID, path) = GRDBMailLibrary.parseFolderID(id) else { return nil }
            conditions.append("message.accountID = ? AND message.folderPath = ?")
            arguments += [accountID.uuidString, path]
        case .allMail:
            break
        }
        var filters = 0
        if query.hasAttachment {
            conditions.append("message.hasAttachments = 1")
            filters += 1
        }
        if query.isUnread {
            conditions.append("(message.flags & \(MessageFlags.seen.rawValue)) = 0")
            filters += 1
        }
        if query.isFlagged {
            conditions.append("(message.flags & \(MessageFlags.flagged.rawValue)) != 0")
            filters += 1
        }
        if let before = query.before?.start(in: calendar) {
            conditions.append("message.date < ?")
            arguments += [before.timeIntervalSince1970]
            filters += 1
        }
        if let after = query.after?.start(in: calendar) {
            conditions.append("message.date >= ?")
            arguments += [after.timeIntervalSince1970]
            filters += 1
        }
        guard match != nil || filters > 0 else { return nil }

        let source = match != nil
            ? "message.*, bm25(messageSearch, \(Self.rankWeights)) AS score FROM messageSearch JOIN message ON message.id = messageSearch.rowid"
            : "message.*, 0.0 AS score FROM message"
        // One row per message: copies of the same Message-ID in several folders of an account
        // (Gmail labels) collapse into the best ranked one.
        sql = """
            WITH hits AS MATERIALIZED (
                SELECT \(source) \(join)
                WHERE \(conditions.joined(separator: " AND "))
            )
            SELECT * FROM (
                SELECT hits.*, ROW_NUMBER() OVER (
                    PARTITION BY accountID, COALESCE(messageID, id) ORDER BY score, date DESC, id
                ) AS copy
                FROM hits
            )
            WHERE copy = 1
            ORDER BY score, date DESC, uid DESC
            LIMIT ?
            """
        arguments += [max(limit, 0)]
        self.arguments = arguments
    }
}

/// FTS5 query text from a parsed search. Every word or phrase is a double-quoted FTS5 string
/// (quotes inside doubled), so no user input is read as FTS5 syntax.
enum FTSExpression {
    /// Free-text terms match any column; the last one, unless typed in quotes, as a prefix, so
    /// results follow every keystroke. Operator values match their column, as a prefix unless
    /// quoted. All parts must match. Nil when no part has a letter or digit to match.
    static func match(for query: ParsedSearchQuery) -> String? {
        var parts: [String] = []
        let free = query.terms.filter { hasWord($0.text) }
        for (index, term) in free.enumerated() {
            parts.append(phrase(term.text, prefix: index == free.count - 1 && !term.isQuoted))
        }
        for (column, terms) in [("subject", query.subject), ("senders", query.from), ("recipients", query.to)] {
            for term in terms where hasWord(term.text) {
                parts.append("\(column) : \(phrase(term.text, prefix: !term.isQuoted))")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " AND ")
    }

    /// `"text"` with inner double quotes doubled, plus `*` for a prefix match.
    static func phrase(_ text: String, prefix: Bool) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" + (prefix ? "*" : "")
    }

    /// Whether the tokenizer finds a word in `text`. A phrase without one would match nothing.
    static func hasWord(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }
}
