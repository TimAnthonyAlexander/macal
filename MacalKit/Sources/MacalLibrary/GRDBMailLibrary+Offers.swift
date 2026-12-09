import Foundation
import GRDB
import MacalCore
import MacalMIME

extension GRDBMailLibrary {
    /// The text of the user's own messages that `message` answers: the cached messages its
    /// In-Reply-To and References name, sent from one of the user's accounts to the sender of
    /// `message`. The one it replies to directly comes first, then the rest of the thread,
    /// newest first. Best effort: empty when nothing matches or a body cannot be read.
    public func ownTextsAnswered(by message: MessageSummary) async -> [String] {
        guard let raw = try? await rawMessage(for: message), let parsed = try? MIMEParser.parse(raw) else { return [] }
        let ids = Self.threadIDs(inReplyTo: parsed.inReplyTo, references: parsed.references)
        guard !ids.isEmpty else { return [] }
        let own = Set(((try? accounts.allAccounts()) ?? []).map { Self.key($0.emailAddress) })
        let senders = Set(message.from.map { Self.key($0.address) })
        guard let candidates = try? await store.dbPool.read({ db in try MailStore.fetchMessages(db, messageIDs: ids) })
        else { return [] }
        var texts: [String] = []
        for sent in Self.ownMessages(candidates, to: senders, ownAddresses: own, order: ids) {
            guard let body = try? await rawMessage(for: sent) else { continue }
            texts.append(SearchableText.body(ofRaw: body))
        }
        return texts
    }

    /// Message-IDs a reply points to, the direct parent first, then References from the end.
    static func threadIDs(inReplyTo: [String], references: [String]) -> [String] {
        var seen = Set<String>()
        return (inReplyTo + references.reversed()).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The messages from one of `ownAddresses` to (To or Cc) one of `recipients`, one per
    /// Message-ID, in the order of `order`.
    static func ownMessages(
        _ candidates: [MessageSummary], to recipients: Set<String>, ownAddresses: Set<String>, order: [String]
    ) -> [MessageSummary] {
        let matching = candidates.filter { summary in
            summary.from.contains { ownAddresses.contains(key($0.address)) }
                && (summary.to + summary.cc).contains { recipients.contains(key($0.address)) }
        }
        return order.compactMap { id in matching.first { $0.messageID == id } }
    }

    private static func key(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

extension MailStore {
    /// Cached messages whose Message-ID is one of `messageIDs`, in any folder or account.
    static func fetchMessages(_ db: Database, messageIDs: [String]) throws -> [MessageSummary] {
        guard !messageIDs.isEmpty else { return [] }
        let ids = String(decoding: try JSONEncoder().encode(messageIDs), as: UTF8.self)
        return try Row.fetchAll(
            db,
            sql: "SELECT * FROM message WHERE messageID IN (SELECT value FROM json_each(?)) ORDER BY date DESC, uid DESC",
            arguments: [ids]
        ).compactMap(Self.summary(from:))
    }
}
