import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Synchronization

/// `MailSyncEngine` over the account repository, the session pool and the `MailStore`.
///
/// Accounts sync concurrently, each on its own session; work for one account (sync,
/// `loadOlder`) runs one at a time. A `syncNow` while that account is already syncing joins
/// the running sync. While started, every account syncs every `syncInterval`.
public actor DefaultMailSyncEngine: MailSyncEngine, MailFolderRefresher {
    /// Shared with `GRDBMailLibrary` so body downloads reuse the sync sessions.
    public nonisolated let sessionPool: MailSessionPool

    private let accounts: any AccountRepository
    private let store: MailStore
    private let syncer: FolderSyncer
    private let syncInterval: Duration
    private let broadcaster = SyncStateBroadcaster()
    /// Downloads the window's bodies after each successful sync. Nil: bodies only on demand.
    private let prefetcher: BodyPrefetcher?

    private var isStarted = false
    private var knownAccounts: [UUID: MailAccount] = [:]
    private var periodicTasks: [UUID: Task<Void, Never>] = [:]
    /// The running or queued sync per account, joined by concurrent sync requests.
    private var syncTasks: [UUID: Task<Void, Never>] = [:]
    /// The last queued unit of work per account; new work waits for it.
    private var tails: [UUID: Task<Void, Never>] = [:]

    /// - Parameters:
    ///   - pageSize: Messages fetched on a folder's first sync and per `loadOlder` call.
    ///   - networkConditions: When given, the bodies of each folder's newest `pageSize`
    ///     messages are downloaded and indexed in the background after every sync, while
    ///     these conditions allow it. Nil downloads bodies only when a message is opened.
    public init(
        accounts: any AccountRepository,
        credentials: any CredentialProvider,
        sessionFactory: any IMAPSessionFactory,
        store: MailStore,
        syncInterval: Duration = .seconds(120),
        pageSize: Int = 200,
        networkConditions: (any NetworkConditions)? = nil
    ) {
        self.accounts = accounts
        self.store = store
        self.syncInterval = syncInterval
        let pool = MailSessionPool(sessionFactory: sessionFactory, credentials: credentials)
        self.sessionPool = pool
        self.syncer = FolderSyncer(store: store, sessions: pool, pageSize: pageSize)
        self.prefetcher = networkConditions.map {
            BodyPrefetcher(store: store, sessions: pool, network: $0, perFolder: pageSize)
        }
    }

    /// Waits for the account's background body downloads to finish. For tests.
    func waitForBodyPrefetch(accountID: UUID) async {
        await prefetcher?.waitUntilIdle(accountID: accountID)
    }

    // MARK: - MailSyncEngine

    public func start() async {
        guard !isStarted else { return }
        isStarted = true
        await reconcileAccounts()
        for id in knownAccounts.keys { startPeriodicSync(id) }
    }

    public func stop() async {
        isStarted = false
        for task in periodicTasks.values { task.cancel() }
        periodicTasks.removeAll()
        for task in syncTasks.values { task.cancel() }
        await prefetcher?.cancelAll()
        for task in Array(tails.values) { await task.value }
        await sessionPool.logoutAll()
    }

    public func accountsChanged() async {
        let added = await reconcileAccounts()
        for id in added {
            if isStarted {
                startPeriodicSync(id)
            } else {
                Task { await self.sync(id) }
            }
        }
    }

    public func syncNow(accountID: UUID?) async {
        refreshKnownAccounts()
        let ids = accountID.map { [$0] } ?? Array(knownAccounts.keys)
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask { await self.sync(id) }
            }
        }
    }

    public func loadOlder(folderID: String) async {
        guard let (accountID, path) = GRDBMailLibrary.parseFolderID(folderID) else { return }
        refreshKnownAccounts()
        guard let account = knownAccounts[accountID] else { return }
        let syncer = self.syncer
        let broadcaster = self.broadcaster
        await enqueue(accountID) {
            do {
                try await syncer.loadOlder(path: path, account: account)
            } catch {
                if let state = Self.failureState(for: error) { broadcaster.set(state, for: accountID) }
            }
        }
    }

    public nonisolated func states() -> AsyncStream<[UUID: AccountSyncState]> {
        broadcaster.stream()
    }

    // MARK: - MailFolderRefresher

    /// Syncs the given folders after the account's queued work. Folders that are not in the
    /// store yet are skipped (the next full sync adds them).
    public func refreshFolders(accountID: UUID, paths: [String]) async {
        refreshKnownAccounts()
        guard let account = knownAccounts[accountID], !paths.isEmpty else { return }
        let syncer = self.syncer
        let broadcaster = self.broadcaster
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        await enqueue(accountID) {
            for path in unique {
                guard !Task.isCancelled else { return }
                do {
                    try await syncer.syncFolder(path: path, account: account)
                } catch IMAPError.commandFailed {
                    continue
                } catch {
                    if let state = Self.failureState(for: error) { broadcaster.set(state, for: accountID) }
                    return
                }
            }
        }
    }

    // MARK: - Accounts

    /// Reads the repository; drops data, sessions and timers of accounts that are gone
    /// (including data left from accounts removed while the app was closed). Returns the IDs
    /// of accounts that are new since the last read. A repository read error changes nothing.
    @discardableResult
    private func reconcileAccounts() async -> [UUID] {
        guard let current = try? accounts.allAccounts() else { return [] }
        let currentIDs = Set(current.map(\.id))
        let cachedIDs = (try? await store.accountIDsWithData()) ?? []
        let removed = Set(knownAccounts.keys).union(cachedIDs).subtracting(currentIDs)
        let added = current.map(\.id).filter { knownAccounts[$0] == nil }

        for account in current {
            knownAccounts[account.id] = account
            if broadcaster.state(for: account.id) == nil {
                broadcaster.set(.idle(lastSync: nil), for: account.id)
            }
        }
        for id in removed {
            knownAccounts[id] = nil
            periodicTasks.removeValue(forKey: id)?.cancel()
            syncTasks[id]?.cancel()
            await prefetcher?.cancel(accountID: id)
            if let tail = tails[id] { await tail.value }
            await sessionPool.remove(accountID: id)
            try? await store.purgeAccount(id)
            broadcaster.remove(id)
        }
        return added
    }

    /// Picks up added or edited accounts without purging anything.
    private func refreshKnownAccounts() {
        guard let current = try? accounts.allAccounts() else { return }
        for account in current {
            knownAccounts[account.id] = account
            if broadcaster.state(for: account.id) == nil {
                broadcaster.set(.idle(lastSync: nil), for: account.id)
            }
        }
    }

    private func startPeriodicSync(_ id: UUID) {
        guard periodicTasks[id] == nil else { return }
        let interval = syncInterval
        periodicTasks[id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sync(id)
                try? await Task.sleep(for: interval)
            }
        }
    }

    // MARK: - Sync

    private func sync(_ id: UUID) async {
        if let running = syncTasks[id] {
            await running.value
            return
        }
        guard let account = knownAccounts[id] else { return }
        let syncer = self.syncer
        let broadcaster = self.broadcaster
        let prefetcher = self.prefetcher
        let task = makeQueuedTask(id) {
            guard !Task.isCancelled else { return }
            let previous = broadcaster.state(for: id)
            broadcaster.set(.syncing, for: id)
            do {
                try await syncer.syncAccount(account)
                broadcaster.set(.idle(lastSync: Date()), for: id)
                // After the previews; runs on its own, so the sync queue does not wait for it.
                await prefetcher?.schedule(account)
            } catch {
                if let state = Self.failureState(for: error) {
                    broadcaster.set(state, for: id)
                } else if let previous {
                    broadcaster.set(previous, for: id)
                }
            }
        }
        syncTasks[id] = task
        await task.value
        if syncTasks[id] == task { syncTasks[id] = nil }
        if tails[id] == task { tails[id] = nil }
    }

    private func enqueue(_ id: UUID, _ work: @escaping @Sendable () async -> Void) async {
        let task = makeQueuedTask(id, work)
        await task.value
        if tails[id] == task { tails[id] = nil }
    }

    /// A task that runs `work` after every earlier unit of work of the account has finished.
    private func makeQueuedTask(_ id: UUID, _ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = tails[id]
        let task = Task.detached {
            await previous?.value
            await work()
        }
        tails[id] = task
        return task
    }

    /// The state an error leaves the account in. Nil for cancellation.
    static func failureState(for error: any Error) -> AccountSyncState? {
        switch error {
        case is CancellationError:
            return nil
        case IMAPError.authenticationFailed:
            return .needsAuthentication
        case let error as CredentialProviderError:
            // A failed token refresh is usually a network problem: retry on the next
            // sync instead of asking the user to sign in again.
            return error.requiresSignIn ? .needsAuthentication : .failed(message: error.localizedDescription)
        default:
            return .failed(message: error.localizedDescription)
        }
    }
}

/// Current sync states plus their subscribers. Synchronous so `states()` can register a
/// subscriber and emit the current value before returning.
final class SyncStateBroadcaster: Sendable {
    private struct State {
        var states: [UUID: AccountSyncState] = [:]
        var subscribers: [UUID: AsyncStream<[UUID: AccountSyncState]>.Continuation] = [:]
    }

    private let state = Mutex(State())

    func stream() -> AsyncStream<[UUID: AccountSyncState]> {
        let key = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: [UUID: AccountSyncState].self, bufferingPolicy: .bufferingNewest(1))
        state.withLock { state in
            state.subscribers[key] = continuation
            continuation.yield(state.states)
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: key) }
        }
        return stream
    }

    func state(for id: UUID) -> AccountSyncState? {
        state.withLock { $0.states[id] }
    }

    func set(_ value: AccountSyncState, for id: UUID) {
        update { $0[id] = value }
    }

    func remove(_ id: UUID) {
        update { $0[id] = nil }
    }

    private func update(_ change: (inout [UUID: AccountSyncState]) -> Void) {
        state.withLock { state in
            let before = state.states
            change(&state.states)
            guard state.states != before else { return }
            for continuation in state.subscribers.values { continuation.yield(state.states) }
        }
    }
}
