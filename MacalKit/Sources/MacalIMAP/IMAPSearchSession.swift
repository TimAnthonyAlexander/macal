import Foundation
import MacalCore
import NIOCore
import NIOIMAP

/// One condition of a server search.
package enum IMAPSearchCriterion: Sendable, Hashable {
    /// Anywhere in the headers or body (TEXT).
    case text(String)
    case from(String)
    /// To and Cc: `OR TO x CC x`.
    case to(String)
    case subject(String)
    case unseen
    case flagged
    /// Internal date earlier than this day (BEFORE).
    case before(SearchDay)
    /// Internal date on this day or later (SINCE).
    case since(SearchDay)
    /// Gmail's own search syntax (X-GM-RAW, X-GM-EXT-1).
    case gmailRaw(String)
}

/// Server-side search, beyond `IMAPSession` (a fixed MacalCore contract). `package` so only
/// MacalKit's own modules see it. `IMAPConnection` and `IMAPWriteConnection` conform;
/// MacalLibrary reaches it by casting the pool's `any IMAPSession`.
package protocol IMAPSearchSession: IMAPSession {
    /// UIDs of the folder's messages that match every criterion (UID SEARCH after EXAMINE),
    /// ascending, with the folder's UIDVALIDITY. Strings that are not ASCII are sent with
    /// CHARSET UTF-8. No criteria means no command and no UIDs. Read-only.
    func searchUIDs(
        in folderPath: String, matching criteria: [IMAPSearchCriterion]
    ) async throws -> (uidValidity: UInt32, uids: [UInt32])
}

extension IMAPConnection: IMAPSearchSession {
    package func searchUIDs(
        in folderPath: String, matching criteria: [IMAPSearchCriterion]
    ) async throws -> (uidValidity: UInt32, uids: [UInt32]) {
        guard let key = Self.searchKey(criteria) else {
            return (try await serialized { try await examine(folderPath) }, [])
        }
        let charset = Self.needsUTF8(criteria) ? CharacterSetName("UTF-8") : nil
        return try await serialized {
            let uidValidity = try await examine(folderPath)
            let reply = try await sendOK(.uidSearch(key: key, charset: charset), name: "UID SEARCH")
            var result = Set<UInt32>()
            for case .untagged(.mailboxData(.search(let identifiers, _))) in reply.responses {
                for identifier in identifiers { result.insert(identifier.rawValue) }
            }
            return (uidValidity, result.sorted())
        }
    }

    /// The criteria ANDed into one key; nil for none.
    static func searchKey(_ criteria: [IMAPSearchCriterion]) -> SearchKey? {
        let keys = criteria.compactMap(searchKey(_:))
        switch keys.count {
        case 0: return nil
        case 1: return keys[0]
        default: return .and(keys)
        }
    }

    private static func searchKey(_ criterion: IMAPSearchCriterion) -> SearchKey? {
        func buffer(_ text: String) -> ByteBuffer { ByteBuffer(string: text) }
        func day(_ day: SearchDay) -> IMAPCalendarDay? {
            IMAPCalendarDay(year: day.year, month: day.month, day: day.day)
        }
        switch criterion {
        case .text(let text): return .text(buffer(text))
        case .from(let text): return .from(buffer(text))
        case .to(let text): return .or(.to(buffer(text)), .cc(buffer(text)))
        case .subject(let text): return .subject(buffer(text))
        case .unseen: return .unseen
        case .flagged: return .flagged
        case .before(let value): return day(value).map(SearchKey.before)
        case .since(let value): return day(value).map(SearchKey.since)
        case .gmailRaw(let text): return .gmailRaw(buffer(text))
        }
    }

    private static func needsUTF8(_ criteria: [IMAPSearchCriterion]) -> Bool {
        criteria.contains { criterion in
            switch criterion {
            case .text(let text), .from(let text), .to(let text), .subject(let text), .gmailRaw(let text):
                !text.unicodeScalars.allSatisfy(\.isASCII)
            case .unseen, .flagged, .before, .since:
                false
            }
        }
    }
}

extension IMAPWriteConnection: IMAPSearchSession {
    package func searchUIDs(
        in folderPath: String, matching criteria: [IMAPSearchCriterion]
    ) async throws -> (uidValidity: UInt32, uids: [UInt32]) {
        try await connection.searchUIDs(in: folderPath, matching: criteria)
    }
}
