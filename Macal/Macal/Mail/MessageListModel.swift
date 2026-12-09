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
        /// Local search results, then the server's hits that are not among them.
        case search(SearchQuery)
    }

    enum ServerSearchState: Equatable {
        case idle
        case searching
        case done
        case failed(String)
    }

    static let pageSize = 100
    /// Server hits per folder searched.
    static let serverSearchLimit = 50

    /// The rows: for a search, the local results followed by `serverMessages`.
    private(set) var messages: [MessageSummary] = []
    /// Server hits of the current search that are not among the local results.
    private(set) var serverMessages: [MessageSummary] = []
    private(set) var serverSearch = ServerSearchState.idle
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
    @ObservationIgnored private var localMessages: [MessageSummary] = []
    @ObservationIgnored private var allServerHits: [MessageSummary] = []
    @ObservationIgnored private var serverTask: Task<Void, Never>?

    var isSearch: Bool {
        if case .search = source { true } else { false }
    }

    func show(
        _ source: Source, library: any MailLibrary, sync: any MailSyncEngine,
        olderFolderIDs: @escaping () -> [String]
    ) {
        self.library = library
        self.sync = sync
        self.olderFolderIDs = olderFolderIDs
        guard source != self.source else { return }
        // From one search to the next the old results stay until the new ones arrive, so
        // the list does not blink on every keystroke.
        let keepsRows = isSearch && { if case .search = source { true } else { false } }()
        self.source = source
        limit = Self.pageSize
        serverTask?.cancel()
        serverTask = nil
        allServerHits = []
        serverMessages = []
        serverSearch = .idle
        if !keepsRows {
            localMessages = []
            messages = []
            hasLoaded = false
        }
        isLoadingOlder = false
        restart(fetchOlderIfShort: false)
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        serverTask?.cancel()
        serverTask = nil
        source = nil
    }

    /// Asks the servers for the current search ("On Server"). Hits arrive cached, so a later
    /// local search finds them too.
    func searchServer() {
        guard case .search(let query) = source, let library else { return }
        serverTask?.cancel()
        serverSearch = .searching
        serverTask = Task { [weak self] in
            do {
                let found = try await library.searchServer(query, limit: Self.serverSearchLimit)
                guard let self, !Task.isCancelled, source == .search(query) else { return }
                allServerHits = found
                serverSearch = .done
                combineSearchRows()
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, source == .search(query) else { return }
                serverSearch = .failed(error.localizedDescription)
            }
        }
    }

    /// Local results first; server hits the local search already shows are left out.
    private func combineSearchRows() {
        let local = Set(localMessages.map(\.id))
        serverMessages = allServerHits.filter { !local.contains($0.id) }
        messages = localMessages + serverMessages
    }

    /// Called when the last row appears.
    func loadMore() {
        guard source != nil, !isLoadingOlder else { return }
        if isSearch {
            // Search pages through the cache only; the server has its own section.
            if localMessages.count >= limit {
                limit += Self.pageSize
                restart(fetchOlderIfShort: false)
            }
            return
        }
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
        guard source != nil, (isSearch ? localMessages.count : messages.count) >= limit else { return }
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
            case .search(let query): library.search(query, limit: limit)
            }
        streamTask = Task { [weak self] in
            var isFirst = true
            for await list in stream {
                guard let self, !Task.isCancelled else { return }
                if isSearch {
                    localMessages = list
                    combineSearchRows()
                } else {
                    messages = list
                }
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
