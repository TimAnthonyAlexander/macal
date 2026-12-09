import Foundation
import MacalCore
import MacalIMAP

/// The IMAP-to-store steps of one account. Stateless; the engine serializes calls per account.
struct FolderSyncer: Sendable {
    let store: MailStore
    let sessions: MailSessionPool
    /// Messages fetched on a folder's first sync and per `loadOlder` page.
    let pageSize: Int

    /// Folder list, then every selectable folder in display order (Inbox first).
    func syncAccount(_ account: MailAccount) async throws {
        let folders = try await sessions.withSession(account) { try await $0.listFolders() }
            .filter { $0.accountID == account.id }
        try Task.checkCancellation()
        try await store.replaceFolders(accountID: account.id, with: folders)
        for folder in FolderOrdering.sorted(folders) where folder.isSelectable {
            try Task.checkCancellation()
            do {
                try await syncFolder(path: folder.path, account: account)
            } catch IMAPError.commandFailed {
                // The server refused STATUS/EXAMINE/FETCH for this one folder (e.g. it was
                // deleted after LIST). Skip it; the other folders still sync.
                continue
            }
        }
    }

    /// STATUS, then: first sync fetches the newest page; later syncs fetch summaries of new
    /// UIDs and only the flags of the cached window, to pick up flag changes and deletions.
    func syncFolder(path: String, account: MailAccount) async throws {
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
            return
        }

        var upserts: [MessageSummary] = []
        var newHighest: UInt32?
        if newestUID > highest {
            let range = (highest + 1)...newestUID
            upserts += try await sessions.withSession(account) { try await $0.fetchSummaries(in: path, uids: range) }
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

        // UIDVALIDITY changed between STATUS and EXAMINE: leave it for the next sync's reset.
        // (Only summaries carry UIDVALIDITY. Flags read in that same instant would be applied
        // to the old rows until the next sync's STATUS resets the folder.)
        guard upserts.allSatisfy({ $0.uidValidity == uidValidity }) else { return }
        guard !upserts.isEmpty || !flagUpdates.isEmpty || !deleted.isEmpty || newHighest != nil else { return }
        try await store.applySync(
            accountID: account.id, path: path, uidValidity: uidValidity, upserting: upserts,
            updatingFlags: flagUpdates, deletingUIDs: deleted, highestSyncedUID: newHighest
        )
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
