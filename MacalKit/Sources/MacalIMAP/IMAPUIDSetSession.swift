import Foundation
import MacalCore

/// Fetches for an arbitrary set of UIDs, beyond `IMAPSession` (a fixed MacalCore contract,
/// which only takes ranges). `package` so only MacalKit's own modules see it. `IMAPConnection`
/// and `IMAPWriteConnection` conform; MacalLibrary reaches it by casting the pool's
/// `any IMAPSession` and falls back to one range call per contiguous run of UIDs otherwise.
package protocol IMAPUIDSetSession: IMAPSession {
    /// Summaries of the messages in `uids` that still exist, ascending by UID. Runs of
    /// consecutive UIDs are sent as ranges, at most `IMAPConnection.fetchChunkSize` UIDs per
    /// UID FETCH. Read-only (EXAMINE).
    func fetchSummaries(in folderPath: String, uidSet uids: [UInt32]) async throws -> [MessageSummary]
    /// Flags of the messages in `uids` that still exist (UID FETCH FLAGS), chunked like
    /// `fetchSummaries(in:uidSet:)`. Read-only (EXAMINE).
    func fetchFlags(in folderPath: String, uidSet uids: [UInt32]) async throws -> [UInt32: MessageFlags]
}

extension IMAPConnection: IMAPUIDSetSession {
    package func fetchSummaries(in folderPath: String, uidSet uids: [UInt32]) async throws -> [MessageSummary] {
        let (chunks, wanted) = Self.setChunks(uids)
        guard !chunks.isEmpty else { return [] }
        return try await serialized {
            let uidValidity = try await examine(folderPath)
            return try await fetchSummaryChunks(chunks, in: folderPath, uidValidity: uidValidity, wanted: wanted.contains)
        }
    }

    package func fetchFlags(in folderPath: String, uidSet uids: [UInt32]) async throws -> [UInt32: MessageFlags] {
        let (chunks, wanted) = Self.setChunks(uids)
        guard !chunks.isEmpty else { return [:] }
        return try await serialized {
            _ = try await examine(folderPath)
            return try await fetchFlagChunks(chunks, wanted: wanted.contains)
        }
    }

    /// The distinct non-zero UIDs, ascending, in chunks of `fetchChunkSize` collapsed into
    /// ranges; plus the set of them.
    static func setChunks(_ uids: [UInt32]) -> (chunks: [[ClosedRange<UInt32>]], wanted: Set<UInt32>) {
        let wanted = Set(uids.filter { $0 > 0 })
        let sorted = wanted.sorted()
        let chunks = stride(from: 0, to: sorted.count, by: fetchChunkSize).map { start in
            ranges(from: sorted[start..<min(start + fetchChunkSize, sorted.count)])
        }
        return (chunks, wanted)
    }
}

extension IMAPWriteConnection: IMAPUIDSetSession {
    package func fetchSummaries(in folderPath: String, uidSet uids: [UInt32]) async throws -> [MessageSummary] {
        try await connection.fetchSummaries(in: folderPath, uidSet: uids)
    }

    package func fetchFlags(in folderPath: String, uidSet uids: [UInt32]) async throws -> [UInt32: MessageFlags] {
        try await connection.fetchFlags(in: folderPath, uidSet: uids)
    }
}
