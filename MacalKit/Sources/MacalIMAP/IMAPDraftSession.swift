import Foundation
import MacalCore
import NIOCore
import NIOIMAP

/// The IMAP operations saving and deleting drafts need beyond `IMAPWriteSession` (which is a
/// fixed MacalCore contract). `package` so only MacalKit's own modules (MacalLibrary and the
/// tests' fakes) see it; the app never does. `IMAPWriteConnection` conforms; MacalLibrary
/// reaches it by casting the pool's `any IMAPWriteSession`.
package protocol IMAPDraftSession: IMAPWriteSession {
    /// Whether the server supports UIDPLUS (RFC 4315), i.e. UID EXPUNGE of single messages.
    func supportsUIDPlus() async -> Bool
    /// APPEND like `append`, but returns UIDVALIDITY and UID from APPENDUID (nil without UIDPLUS).
    func appendReportingUID(
        _ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?
    ) async throws -> (uidValidity: UInt32, uid: UInt32)?
    /// The folder's current UIDVALIDITY, from a fresh EXAMINE (also when the folder is open),
    /// so the write that follows re-SELECTs it and sees messages APPENDed meanwhile.
    func uidValidity(of folderPath: String) async throws -> UInt32
    /// UIDs of the messages in the folder whose Message-ID is exactly `messageID` (without
    /// angle brackets): UID SEARCH HEADER Message-ID "<id>", then each hit's ENVELOPE is
    /// checked, since HEADER search matches substrings. Read-only (fresh EXAMINE). Ascending.
    func uids(withMessageID messageID: String, in folderPath: String) async throws -> [UInt32]
}

extension IMAPConnection {
    func supportsUIDPlus() -> Bool {
        capabilities.contains(.uidPlus)
    }

    func appendReportingUID(
        _ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?
    ) async throws -> (uidValidity: UInt32, uid: UInt32)? {
        try requireWritable()
        let command = try Self.appendCommand(rawMessage, to: folderPath, flags: flags, date: date)
        return try await serialized {
            let reply = try await sendOK(command, name: "APPEND")
            guard case .uidAppend(let code) = reply.text.code, let uid = code.uids.set.first?.rawValue else { return nil }
            return (UInt32(code.uidValidity), uid)
        }
    }

    func uidValidity(of folderPath: String) async throws -> UInt32 {
        try await serialized {
            // Always a fresh EXAMINE: Gmail keeps showing an open folder as it was when it was
            // opened, so a draft APPENDed since then would be invisible to the next write.
            opened = nil
            return try await examine(folderPath)
        }
    }

    func uids(withMessageID messageID: String, in folderPath: String) async throws -> [UInt32] {
        let wanted = messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t"))
        guard !wanted.isEmpty, !wanted.unicodeScalars.contains(where: { $0.value < 0x20 || $0 == "\"" || $0 == "\\" }) else {
            throw IMAPError.protocolError("Not a searchable Message-ID.")
        }
        return try await serialized {
            // Fresh EXAMINE, as in `uidValidity(of:)`.
            opened = nil
            _ = try await examine(folderPath)
            let search = try await sendOK(
                .uidSearch(key: .header("Message-ID", ByteBuffer(string: "<\(wanted)>"))), name: "UID SEARCH")
            var hits = Set<UInt32>()
            for case .untagged(.mailboxData(.search(let identifiers, _))) in search.responses {
                for identifier in identifiers { hits.insert(identifier.rawValue) }
            }
            guard !hits.isEmpty else { return [] }
            let sorted = hits.sorted()
            let fetch = try await sendOK(
                .uidFetch(Self.uidSet(Self.ranges(from: sorted[...])), [.uid, .envelope], []), name: "UID FETCH")
            var exact = Set<UInt32>()
            for message in FetchAssembler.messages(from: fetch.responses) {
                guard let uid = message.uid, hits.contains(uid),
                      let id = message.envelope?.messageID.flatMap({ MessageMapping.messageID(String($0)) }),
                      id == wanted
                else { continue }
                exact.insert(uid)
            }
            return exact.sorted()
        }
    }
}

extension IMAPWriteConnection: IMAPDraftSession {
    package func supportsUIDPlus() async -> Bool {
        await connection.supportsUIDPlus()
    }

    package func appendReportingUID(
        _ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?
    ) async throws -> (uidValidity: UInt32, uid: UInt32)? {
        try await connection.appendReportingUID(rawMessage, to: folderPath, flags: flags, date: date)
    }

    package func uidValidity(of folderPath: String) async throws -> UInt32 {
        try await connection.uidValidity(of: folderPath)
    }

    package func uids(withMessageID messageID: String, in folderPath: String) async throws -> [UInt32] {
        try await connection.uids(withMessageID: messageID, in: folderPath)
    }
}
