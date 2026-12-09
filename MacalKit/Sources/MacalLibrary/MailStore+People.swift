import Foundation
import GRDB
import MacalCore

extension MailStore {
    /// Messages dated `since` or later sent by one of `fromAddresses` (lowercased, trimmed keys
    /// as in `messageAddress.addressKey`), newest first, at most `limit`. Copies of a Message-ID
    /// in several folders of one account collapse into one row, the Inbox copy first. Trash and
    /// Junk are skipped.
    ///
    /// `messageAddress` holds From, To and Cc together, so its index finds the candidates and
    /// the From header decides.
    static func fetchMessages(
        _ db: Database, fromAddresses: Set<String>, since: Date, limit: Int
    ) throws -> [MessageSummary] {
        guard !fromAddresses.isEmpty, limit > 0 else { return [] }
        let keys = String(decoding: try JSONEncoder().encode(fromAddresses.sorted()), as: UTF8.self)
        let start = since.timeIntervalSince1970
        return try Row.fetchAll(
            db,
            sql: """
                WITH hits AS MATERIALIZED (
                    SELECT message.*, folder.role = ? AS inInbox FROM message
                    JOIN folder ON folder.accountID = message.accountID AND folder.path = message.folderPath
                    WHERE message.id IN (
                            SELECT messageRowID FROM messageAddress INDEXED BY messageAddress_on_key
                            WHERE addressKey IN (SELECT value FROM json_each(?)) AND date >= ?
                        )
                        AND message.date >= ?
                        AND folder.role NOT IN (?, ?)
                        AND EXISTS (
                            SELECT 1 FROM json_each(message.fromJSON)
                            WHERE lower(trim(json_extract(value, '$.address'))) IN (SELECT value FROM json_each(?))
                        )
                )
                SELECT * FROM (
                    SELECT hits.*, ROW_NUMBER() OVER (
                        PARTITION BY accountID, COALESCE(messageID, id) ORDER BY inInbox DESC, date DESC, id
                    ) AS copy
                    FROM hits
                )
                WHERE copy = 1
                ORDER BY date DESC, uid DESC
                LIMIT ?
                """,
            arguments: [
                FolderRole.inbox.rawValue, keys, start, start,
                FolderRole.trash.rawValue, FolderRole.junk.rawValue, keys, limit,
            ]
        ).compactMap(Self.summary(from:))
    }
}
