import Foundation
import MacalCore
import MacalIMAP

/// The IMAP-to-store steps of one account. Stateless; the engine serializes calls per account.
struct FolderSyncer: Sendable {
    let store: MailStore
    let sessions: MailSessionPool
    /// Messages fetched on a folder's first sync and per `loadOlder` page.
    let pageSize: Int
    /// Receives unread messages that arrived in an inbox since its last sync. Never fed by a
    /// folder's first sync, so a new account or a reset folder does not count as new mail.
    var newMail: NewMailBroadcaster? = nil

    /// Folder list, then every selectable folder in display order (Inbox first), then the
    /// previews of every folder in the same order. Previews come last because they cost a
    /// body fetch per message: every folder's list is current before the first one is fetched.
    func syncAccount(_ account: MailAccount) async throws {
        let folders = try await sessions.withSession(account) { try await $0.listFolders() }
            .filter { $0.accountID == account.id }
        try Task.checkCancellation()
        try await store.replaceFolders(accountID: account.id, with: folders)
        let selectable = FolderOrdering.sorted(folders).filter(\.isSelectable)
        for folder in selectable {
            try Task.checkCancellation()
            do {
                try await syncFolderSummaries(path: folder.path, account: account)
            } catch IMAPError.commandFailed {
                // The server refused STATUS/EXAMINE/FETCH for this one folder (e.g. it was
                // deleted after LIST). Skip it; the other folders still sync.
                continue
            }
        }
        for folder in selectable {
            try await fillPreviews(path: folder.path, account: account)
        }
    }

    /// One folder's summaries (`syncFolderSummaries`), then its previews.
    func syncFolder(path: String, account: MailAccount) async throws {
        try await syncFolderSummaries(path: path, account: account)
        try await fillPreviews(path: path, account: account)
    }

    /// At most this many rows below the window (`lowestSyncedUID`) per folder, the newest unread
    /// first, then read ones. Unread messages beyond it stay uncached, so a folder with 100k
    /// unread costs at most this many summaries (once) and this many flags per sync. While this
    /// many unread rows are already cached below the window the UNSEEN search is skipped too.
    static let belowWindowLimit = 2_000

    /// STATUS, then: first sync fetches the newest page; later syncs fetch summaries of new
    /// UIDs and only the flags of the cached window (and of the unread rows cached below it),
    /// to pick up flag changes and deletions. Finally caches unread messages below the window.
    func syncFolderSummaries(path: String, account: MailAccount) async throws {
        let status = try await sessions.withSession(account) { try await $0.status(of: path) }
        guard let folder = try await store.beginFolderSync(accountID: account.id, path: path, status: status) else {
            return
        }
        let uidValidity = status.uidValidity
        // Without UIDNEXT there is no safe way to tell new from old UIDs.
        guard status.uidNext > 0 else { return }
        let newestUID = status.uidNext - 1

        guard let highest = folder.highestSyncedUID, let lowest = folder.lowestSyncedUID else {
            // First sync of this folder (or of this UIDVALIDITY).
            if status.messageCount == 0 || newestUID == 0 {
                try await store.applySync(
                    accountID: account.id, path: path, uidValidity: uidValidity, upserting: [],
                    highestSyncedUID: newestUID, lowestSyncedUID: 1
                )
                return
            }
            let page = try await fetchNewest(
                path: path, account: account, below: status.uidNext, messageCount: status.messageCount)
            guard page.summaries.allSatisfy({ $0.uidValidity == uidValidity }) else { return }
            try await store.applySync(
                accountID: account.id, path: path, uidValidity: uidValidity, upserting: page.summaries,
                highestSyncedUID: newestUID, lowestSyncedUID: page.lowestUID
            )
            try await cacheUnseenBelowWindow(path: path, account: account, status: status, lowest: page.lowestUID)
            return
        }

        var upserts: [MessageSummary] = []
        var newHighest: UInt32?
        var arrived: [MessageSummary] = []
        if newestUID > highest {
            let range = (highest + 1)...newestUID
            arrived = try await sessions.withSession(account) { try await $0.fetchSummaries(in: path, uids: range) }
            upserts += arrived
            newHighest = newestUID
        }

        // The cached window only needs flags and existence: FLAGS is all that can change on a
        // message, so its summary is not fetched again.
        var flagUpdates: [UInt32: MessageFlags] = [:]
        var deleted: [UInt32] = []
        if lowest <= highest {
            let window = lowest...highest
            let current = try await sessions.withSession(account) { try await $0.fetchFlags(in: path, uids: window) }
            let cached = try await store.cachedFlags(
                accountID: account.id, path: path, uidValidity: uidValidity, in: window)
            deleted = cached.keys.filter { current[$0] == nil }.sorted()
            flagUpdates = current.filter { uid, flags in cached[uid].map { $0 != flags } ?? false }
            // Messages in the window that are not cached (should not happen; repairs a gap).
            let missing = current.keys.filter { cached[$0] == nil }
            if let low = missing.min(), let high = missing.max() {
                let wanted = Set(missing)
                upserts += try await sessions.withSession(account) { try await $0.fetchSummaries(in: path, uids: low...high) }
                    .filter { wanted.contains($0.uid) }
            }
        }

        // Rows below the window (unread messages cached by `cacheUnseenBelowWindow`): flags
        // and existence by UID set, so one read elsewhere turns read and a deleted one goes.
        if lowest > 1 {
            let cachedBelow = try await store.cachedFlags(
                accountID: account.id, path: path, uidValidity: uidValidity, in: 1...(lowest - 1))
            if !cachedBelow.isEmpty {
                let current = try await fetchFlags(path: path, account: account, uids: Array(cachedBelow.keys))
                deleted += cachedBelow.keys.filter { current[$0] == nil }.sorted()
                for (uid, flags) in current where cachedBelow[uid] != flags { flagUpdates[uid] = flags }
            }
        }

        // UIDVALIDITY changed between STATUS and EXAMINE: leave it for the next sync's reset.
        // (Only summaries carry UIDVALIDITY. Flags read in that same instant would be applied
        // to the old rows until the next sync's STATUS resets the folder.)
        guard upserts.allSatisfy({ $0.uidValidity == uidValidity }) else { return }
        if !upserts.isEmpty || !flagUpdates.isEmpty || !deleted.isEmpty || newHighest != nil {
            try await store.applySync(
                accountID: account.id, path: path, uidValidity: uidValidity, upserting: upserts,
                updatingFlags: flagUpdates, deletingUIDs: deleted, highestSyncedUID: newHighest
            )
        }
        if let newMail, folder.folder.role == .inbox {
            let fresh = Self.freshMail(among: arrived, wasMoved: store.wasRecentlyMoved(messageID:))
            if !fresh.isEmpty { newMail.publish(fresh) }
        }
        try await cacheUnseenBelowWindow(path: path, account: account, status: status, lowest: lowest)
    }

    /// The messages among those that arrived above the synced window that count as new mail:
    /// unread, and not a message Macal itself just moved here.
    static func freshMail(among arrived: [MessageSummary], wasMoved: (String?) -> Bool) -> [MessageSummary] {
        arrived.filter { !$0.flags.contains(.seen) && !wasMoved($0.messageID) }
    }

    /// Previews fetched per folder per call at most; the rest follow on later syncs, so the
    /// first sync of a huge account stays bounded.
    static let previewLimit = 300
    /// UIDs per `fetchPreviews` call. Each batch is stored as it arrives, so the list fills in
    /// while the rest load.
    static let previewBatchSize = 50

    /// `fillPreviews(path:account:uidValidity:among:)` for the folder's stored UIDVALIDITY.
    func fillPreviews(path: String, account: MailAccount) async throws {
        guard let uidValidity = try await store.folder(accountID: account.id, path: path)?.uidValidity else { return }
        try await fillPreviews(path: path, account: account, uidValidity: uidValidity)
    }

    /// Runs after the folder's summaries are stored, so the list shows first. Fetches the
    /// previews of cached messages that have none (`preview IS NULL`), newest first, at most
    /// `previewLimit`; with `uids`, only among those. Previews are cosmetic: a failure ends
    /// this step without failing the sync, and the next sync tries again.
    func fillPreviews(path: String, account: MailAccount, uidValidity: UInt32, among uids: [UInt32]? = nil) async throws {
        let missing = try await store.uidsLackingPreview(
            accountID: account.id, path: path, uidValidity: uidValidity, among: uids, limit: Self.previewLimit)
        for start in stride(from: 0, to: missing.count, by: Self.previewBatchSize) {
            try Task.checkCancellation()
            let batch = Array(missing[start..<min(start + Self.previewBatchSize, missing.count)])
            let previews: [UInt32: String]
            do {
                previews = try await sessions.withSession(account) { session in
                    guard let session = session as? any IMAPPreviewSession else { return [:] }
                    return try await session.fetchPreviews(in: path, uidValidity: uidValidity, uids: batch)
                }
            } catch let error as CancellationError {
                throw error
            } catch {
                return
            }
            guard !previews.isEmpty else { return }
            try await store.storePreviews(accountID: account.id, path: path, uidValidity: uidValidity, previews)
        }
    }

    /// The window holds only the newest `pageSize` messages, but STATUS UNSEEN (the sidebar
    /// count) covers the whole folder. Caches the unread messages below the window as rows
    /// outside it, so unread lists match the count. `lowestSyncedUID` is not moved: these rows
    /// are sparse, and `loadOlder` still pages down from the window's bound (upserting over
    /// them). Skipped when nothing is unread, the whole folder is in the window, the cached
    /// unread rows already match STATUS UNSEEN, or `belowWindowLimit` unread rows are cached
    /// below the window. Rows below the window stay within `belowWindowLimit`: the newest
    /// unread are kept, then the newest read; the rest are dropped.
    func cacheUnseenBelowWindow(
        path: String, account: MailAccount, status: FolderStatus, lowest: UInt32
    ) async throws {
        guard status.unseenCount > 0, lowest > 1 else { return }
        let uidValidity = status.uidValidity
        let cachedUnseen = try await store.cachedUnseenCount(accountID: account.id, path: path, uidValidity: uidValidity)
        guard cachedUnseen != status.unseenCount else { return }
        let cachedBelow = try await store.cachedFlags(
            accountID: account.id, path: path, uidValidity: uidValidity, in: 1...(lowest - 1))
        let unreadBelow = cachedBelow.filter { !$0.value.contains(.seen) }.keys
        guard unreadBelow.count < Self.belowWindowLimit else { return }

        let unseen = try await sessions.withSession(account) { try await $0.searchUnseen(in: path) }
        let missing = unseen.filter { $0 < lowest && cachedBelow[$0] == nil }
        guard !missing.isEmpty else { return }

        let readBelow = cachedBelow.filter { $0.value.contains(.seen) }.keys
        let ranked = (missing + unreadBelow).sorted(by: >) + readBelow.sorted(by: >)
        let kept = Set(ranked.prefix(Self.belowWindowLimit))
        let toFetch = missing.filter(kept.contains)
        let dropped = cachedBelow.keys.filter { !kept.contains($0) }.sorted()
        guard !toFetch.isEmpty else { return }

        let summaries = try await fetchSummaries(path: path, account: account, uids: toFetch)
        guard summaries.allSatisfy({ $0.uidValidity == uidValidity }) else { return }
        try await store.applySync(
            accountID: account.id, path: path, uidValidity: uidValidity, upserting: summaries,
            deletingUIDs: dropped
        )
    }

    /// Summaries of the existing messages among `uids` (any order, sparse). One UID FETCH per
    /// 500 UIDs on a real connection; other sessions get one range fetch per run of UIDs.
    func fetchSummaries(path: String, account: MailAccount, uids: [UInt32]) async throws -> [MessageSummary] {
        let sorted = Array(Set(uids)).sorted()
        guard !sorted.isEmpty else { return [] }
        let wanted = Set(sorted)
        return try await sessions.withSession(account) { session in
            if let session = session as? any IMAPUIDSetSession {
                return try await session.fetchSummaries(in: path, uidSet: sorted)
            }
            var result: [MessageSummary] = []
            for range in IMAPConnection.ranges(from: sorted[...]) {
                result += try await session.fetchSummaries(in: path, uids: range).filter { wanted.contains($0.uid) }
            }
            return result
        }
    }

    /// Flags of the existing messages among `uids`, fetched like `fetchSummaries(path:account:uids:)`.
    func fetchFlags(path: String, account: MailAccount, uids: [UInt32]) async throws -> [UInt32: MessageFlags] {
        let sorted = Array(Set(uids)).sorted()
        guard !sorted.isEmpty else { return [:] }
        let wanted = Set(sorted)
        return try await sessions.withSession(account) { session in
            if let session = session as? any IMAPUIDSetSession {
                return try await session.fetchFlags(in: path, uidSet: sorted)
            }
            var result: [UInt32: MessageFlags] = [:]
            for range in IMAPConnection.ranges(from: sorted[...]) {
                for (uid, flags) in try await session.fetchFlags(in: path, uids: range) where wanted.contains(uid) {
                    result[uid] = flags
                }
            }
            return result
        }
    }

    /// The next page below the folder's cached window.
    func loadOlder(path: String, account: MailAccount) async throws {
        guard let folder = try await store.folder(accountID: account.id, path: path),
              folder.folder.isSelectable,
              let uidValidity = folder.uidValidity,
              let lowest = folder.lowestSyncedUID, lowest > 1
        else { return }
        let page = try await fetchNewest(path: path, account: account, below: lowest, messageCount: nil)
        guard page.summaries.allSatisfy({ $0.uidValidity == uidValidity }) else { return }
        try await store.applySync(
            accountID: account.id, path: path, uidValidity: uidValidity, upserting: page.summaries,
            lowestSyncedUID: page.lowestUID
        )
        try await fillPreviews(path: path, account: account, uidValidity: uidValidity, among: page.summaries.map(\.uid))
    }

    /// Up to `pageSize` of the newest messages with UID < `upperExclusive`, walking down in
    /// growing chunks while the UID range is sparse. `lowestUID` is the new window bound: every
    /// existing message from there up to `upperExclusive - 1` is in `summaries`.
    func fetchNewest(
        path: String, account: MailAccount, below upperExclusive: UInt32, messageCount: Int?
    ) async throws -> (summaries: [MessageSummary], lowestUID: UInt32) {
        guard upperExclusive > 1 else { return ([], 1) }
        let top = upperExclusive - 1

        // The whole folder fits in one page: one fetch (the session searches wide ranges first).
        if let messageCount, messageCount <= pageSize {
            let all = try await sessions.withSession(account) { try await $0.fetchSummaries(in: path, uids: 1...top) }
            return (all, 1)
        }

        var collected: [MessageSummary] = []
        var upper = top
        var span = UInt32(clamping: max(pageSize, 1))
        while true {
            try Task.checkCancellation()
            let lower = upper >= span ? upper - span + 1 : 1
            let range = lower...upper
            collected += try await sessions.withSession(account) { try await $0.fetchSummaries(in: path, uids: range) }
            if collected.count >= pageSize {
                let newest = collected.sorted { $0.uid > $1.uid }
                if newest.count == pageSize { return (newest, lower) }
                let kept = Array(newest.prefix(pageSize))
                return (kept, kept.last?.uid ?? lower)
            }
            if lower == 1 { return (collected, 1) }
            upper = lower - 1
            span = span > UInt32.max / 2 ? UInt32.max : span * 2
        }
    }
}
