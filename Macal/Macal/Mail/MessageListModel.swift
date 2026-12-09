import Foundation
import MacalKit
import Observation

/// The message list of one role across accounts or one folder: a growing window onto the local cache,
/// asking the sync engine for older mail when the cache runs out.
@MainActor
@Observable
final class MessageListModel {
    enum Source: Hashable {
        case role(FolderRole)
        case folder(String)
    }

    static let pageSize = 100

    private(set) var messages: [MessageSummary] = []
    /// False until the cache answered for the current source.
    private(set) var hasLoaded = false
    private(set) var isLoadingOlder = false

    @ObservationIgnored private(set) var source: Source?
    @ObservationIgnored private var limit = MessageListModel.pageSize
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var library: (any MailLibrary)?
    @ObservationIgnored private var sync: (any MailSyncEngine)?
    /// The folders `loadOlder` is called for: the folder itself, or every account's folders of the role.
    @ObservationIgnored private var olderFolderIDs: () -> [String] = { [] }

    func show(
        _ source: Source, library: any MailLibrary, sync: any MailSyncEngine,
        olderFolderIDs: @escaping () -> [String]
    ) {
        self.library = library
        self.sync = sync
        self.olderFolderIDs = olderFolderIDs
        guard source != self.source else { return }
        self.source = source
        limit = Self.pageSize
        messages = []
        hasLoaded = false
        isLoadingOlder = false
        restart(fetchOlderIfShort: false)
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        source = nil
    }

    /// Called when the last row appears.
    func loadMore() {
        guard source != nil, !isLoadingOlder else { return }
        if messages.count >= limit {
            limit += Self.pageSize
            restart(fetchOlderIfShort: true)
        } else {
            fetchOlder()
        }
    }

    /// Grows the window over the local cache only, never asking servers for older mail.
    /// Used by the unread-only filter, which may need many pages to find a few unread rows.
    func loadMoreCached() {
        guard source != nil, messages.count >= limit else { return }
        limit += Self.pageSize
        restart(fetchOlderIfShort: false)
    }

    private func restart(fetchOlderIfShort: Bool) {
        streamTask?.cancel()
        guard let library, let source else { return }
        let limit = limit
        let stream: AsyncStream<[MessageSummary]> =
            switch source {
            case .role(let role): library.messages(role: role, limit: limit)
            case .folder(let id): library.messages(folderID: id, limit: limit)
            }
        streamTask = Task { [weak self] in
            var isFirst = true
            for await list in stream {
                guard let self, !Task.isCancelled else { return }
                messages = list
                hasLoaded = true
                if isFirst && fetchOlderIfShort && list.count < limit {
                    fetchOlder()
                }
                isFirst = false
            }
        }
    }

    private func fetchOlder() {
        guard let sync, !isLoadingOlder else { return }
        let ids = olderFolderIDs()
        guard !ids.isEmpty else { return }
        isLoadingOlder = true
        Task { [weak self] in
            for id in ids {
                await sync.loadOlder(folderID: id)
            }
            self?.isLoadingOlder = false
        }
    }
}
