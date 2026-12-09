import Foundation
import MacalCore
import MacalMIME
import NIOIMAP

/// Message previews from partial body fetches, beyond `IMAPSession` (a fixed MacalCore
/// contract). `package` so only MacalKit's own modules see it. `IMAPConnection` and
/// `IMAPWriteConnection` conform; MacalLibrary reaches it by casting the pool's
/// `any IMAPSession` and fetches no previews for sessions without it.
package protocol IMAPPreviewSession: IMAPSession {
    /// The preview text (`MessagePreview`) of each message in `uids` that still exists, keyed
    /// by UID. An empty string for a message without a text part. Stops early, with what it
    /// has, when the folder's UIDVALIDITY is not `uidValidity` (the UIDs would name other
    /// messages). Read-only: EXAMINE and partial BODY.PEEK fetches, so \Seen is never set.
    func fetchPreviews(in folderPath: String, uidValidity: UInt32, uids: [UInt32]) async throws -> [UInt32: String]
}

extension IMAPConnection: IMAPPreviewSession {
    /// UIDs per UID FETCH BODYSTRUCTURE.
    static let previewStructureChunkSize = 100
    /// UIDs per partial body fetch. Servers read each message from storage for a body fetch
    /// (Gmail: about 30 ms each), so this bounds how long a body download that queues behind
    /// a preview fetch waits.
    static let previewBodyChunkSize = 25
    /// The second, larger fetch for HTML parts whose first bytes held no text (newsletters
    /// with tens of kilobytes of CSS in the head).
    static let previewHTMLRetryLength = 65_536

    /// Per `previewStructureChunkSize` UIDs: `UID FETCH <set> (UID BODYSTRUCTURE)` picks each
    /// message's preview part (`MessageMapping.previewPart`). The messages are then grouped by
    /// that part's section and fetch length (2 KB for text/plain, 8 KB for HTML), and each
    /// group is fetched in commands of at most `previewBodyChunkSize` UIDs:
    /// `UID FETCH <set> (UID BODY.PEEK[<section>]<0.<length>>)`. Almost every preview part is
    /// 1, 1.1 or 1.1.1, so there are few groups. HTML parts that came out empty although they
    /// are longer are fetched once more with `previewHTMLRetryLength`. The session is released
    /// between commands, so other calls (a body download) run in between.
    package func fetchPreviews(in folderPath: String, uidValidity: UInt32, uids: [UInt32]) async throws -> [UInt32: String] {
        let sorted = Set(uids.filter { $0 > 0 }).sorted()
        var previews: [UInt32: String] = [:]
        for start in stride(from: 0, to: sorted.count, by: Self.previewStructureChunkSize) {
            let chunk = sorted[start..<min(start + Self.previewStructureChunkSize, sorted.count)]
            guard let parts = try await previewParts(chunk, in: folderPath, uidValidity: uidValidity) else { break }
            for (uid, part) in parts where part == nil { previews[uid] = "" }

            var retry: [UInt32: PreviewPart] = [:]
            let groups = Dictionary(grouping: parts.compactMap { uid, part in part.map { (uid, $0) } }) {
                PreviewGroup(section: $0.1.section, length: $0.1.byteLimit)
            }
            for (group, members) in groups.sorted(by: { $0.key < $1.key }) {
                let fetched = try await previewBodies(
                    Dictionary(uniqueKeysWithValues: members), group: group, in: folderPath, uidValidity: uidValidity)
                guard let fetched else { return previews }
                for (uid, preview) in fetched {
                    previews[uid] = preview
                    if let part = parts[uid] ?? nil, part.isHTML, preview.isEmpty, part.size > group.length {
                        retry[uid] = part
                    }
                }
            }
            for (section, members) in Dictionary(grouping: retry, by: \.value.section).sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                let group = PreviewGroup(section: section, length: Self.previewHTMLRetryLength)
                let fetched = try await previewBodies(
                    Dictionary(uniqueKeysWithValues: members.map { ($0.key, $0.value) }), group: group,
                    in: folderPath, uidValidity: uidValidity)
                guard let fetched else { return previews }
                previews.merge(fetched) { _, new in new }
            }
        }
        return previews
    }

    /// The preview part of every message in `chunk` that exists (nil for one without a text
    /// part or with a BODYSTRUCTURE the parser could not read). Nil if UIDVALIDITY changed.
    private func previewParts(
        _ chunk: ArraySlice<UInt32>, in folderPath: String, uidValidity: UInt32
    ) async throws -> [UInt32: PreviewPart?]? {
        try await serialized {
            guard try await examine(folderPath) == uidValidity else { return nil }
            let reply = try await sendOK(
                .uidFetch(Self.uidSet(Self.ranges(from: chunk)), [.uid, .bodyStructure(extensions: true)], []),
                name: "UID FETCH"
            )
            let wanted = Set(chunk)
            var parts: [UInt32: PreviewPart?] = [:]
            for message in FetchAssembler.messages(from: reply.responses) {
                guard let uid = message.uid, wanted.contains(uid) else { continue }
                let part = message.bodyStructure.flatMap(MessageMapping.previewPart)
                // An unsolicited FETCH without BODYSTRUCTURE must not hide the real one.
                if part != nil || parts[uid] == nil { parts[uid] = .some(part) }
            }
            return parts
        }
    }

    /// The decoded previews of `parts`, all with the same section, fetched `group.length`
    /// bytes at a time in commands of `previewBodyChunkSize` UIDs. A message the server sent
    /// no bytes for gets an empty preview. Nil if UIDVALIDITY changed.
    private func previewBodies(
        _ parts: [UInt32: PreviewPart], group: PreviewGroup, in folderPath: String, uidValidity: UInt32
    ) async throws -> [UInt32: String]? {
        let section = SectionSpecifier(part: SectionSpecifier.Part(group.section))
        let uids = parts.keys.sorted()
        var previews: [UInt32: String] = [:]
        for start in stride(from: 0, to: uids.count, by: Self.previewBodyChunkSize) {
            let chunk = uids[start..<min(start + Self.previewBodyChunkSize, uids.count)]
            let bodies = try await serialized { () async throws -> [UInt32: Data]? in
                guard try await examine(folderPath) == uidValidity else { return nil }
                let reply = try await sendOK(
                    .uidFetch(
                        Self.uidSet(Self.ranges(from: chunk)),
                        [.uid, .bodySection(peek: true, section, 0...UInt32(group.length - 1))],
                        []
                    ),
                    name: "UID FETCH",
                    streamLimit: chunk.count * group.length + Self.defaultStreamLimit
                )
                let wanted = Set(chunk)
                var bodies: [UInt32: Data] = [:]
                for message in FetchAssembler.messages(from: reply.responses) {
                    guard let uid = message.uid, wanted.contains(uid) else { continue }
                    for (kind, bytes) in message.sections {
                        if case .body(let returned, _) = kind, returned.part == section.part {
                            bodies[uid] = Data(bytes.readableBytesView)
                        }
                    }
                }
                return bodies
            }
            guard let bodies else { return nil }
            for uid in chunk {
                guard let part = parts[uid] else { continue }
                let body = bodies[uid] ?? Data()
                previews[uid] = MessagePreview.preview(
                    partial: body, transferEncoding: part.encoding, charset: part.charset, isHTML: part.isHTML,
                    isTruncated: body.count < part.size
                )
            }
        }
        return previews
    }
}

/// Messages whose previews are fetched with one command: same section, same length.
struct PreviewGroup: Hashable, Comparable {
    var section: [Int]
    var length: Int

    static func < (lhs: PreviewGroup, rhs: PreviewGroup) -> Bool {
        lhs.section != rhs.section ? lhs.section.lexicographicallyPrecedes(rhs.section) : lhs.length < rhs.length
    }
}

extension IMAPWriteConnection: IMAPPreviewSession {
    package func fetchPreviews(in folderPath: String, uidValidity: UInt32, uids: [UInt32]) async throws -> [UInt32: String] {
        try await connection.fetchPreviews(in: folderPath, uidValidity: uidValidity, uids: uids)
    }
}
