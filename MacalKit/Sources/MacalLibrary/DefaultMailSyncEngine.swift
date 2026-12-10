import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Synchronization

/// `MailSyncEngine` over the account repository, the session pool and the `MailStore`.
///
/// Accounts sync concurrently, each on its own session; work for one account (sync,
/// `loadOlder`) runs one at a time. A `syncNow` while that account is already syncing joins
/// the running sync. While started, every account syncs every `syncInterval`, and with an
/// `idleSessions` factory each account's inbox is also watched with IDLE on a connection of
/// its own, so new mail is synced within seconds.
public actor DefaultMailSyncEngine: MailSyncEngine, MailFolderRefresher, NewMailSource {
    /// Shared with `GRDBMailLibrary` so body downloads reuse the sync sessions.
    public nonisolated let sessionPool: MailSessionPool

    private let accounts: any AccountRepository
    private let credentials: any CredentialProvider
    private let store: MailStore
    private let syncer: FolderSyncer
    private let syncInterval: Duration
    private let broadcaster = SyncStateBroadcaster()
    private let newMailBroadcaster = NewMailBroadcaster()
    /// Downloads the window's bodies after each successful sync. Nil: bodies only on demand.
    private let prefetcher: BodyPrefetcher?
    /// Opens the IDLE connections. Nil: no IDLE, new mail arrives with the periodic sync.
    private let idleSessions: (any IMAPWriteSessionFactory)?

    private var isStarted = false
    private var knownAccounts: [UUID: MailAccount] = [:]
    private var periodicTasks: [UUID: Task<Void, Never>] = [:]
    /// The inbox watcher per account (`watchInbox`).
    private var watchTasks: [UUID: Task<Void, Never>] = [:]
    /// The running or queued sync per account, joined by concurrent sync requests.
    private var syncTasks: [UUID: Task<Void, Never>] = [:]
    /// The last queued unit of work per account; new work waits for it.
    private var tails: [UUID: Task<Void, Never>] = [:]

    /// - Parameters:
    ///   - pageSize: Messages fetched on a folder's first sync and per `loadOlder` call.
    ///   - networkConditions: When given, the bodies of each folder's newest `pageSize`
    ///     messages are downloaded and indexed in the background after every sync, while
    ///     these conditions allow it. Nil downloads bodies only when a message is opened.
    ///   - idleSessions: Opens one extra connection per account that waits in its inbox with
    ///     IDLE and syncs the inbox when the server reports a change. Nil: no IDLE.
    public init(
        accounts: any AccountRepository,
        credentials: any CredentialProvider,
        sessionFactory: any IMAPSessionFactory,
        store: MailStore,
        syncInterval: Duration = .seconds(120),
        pageSize: Int = 200,
        networkConditions: (any NetworkConditions)? = nil,
        idleSessions: (any IMAPWriteSessionFactory)? = nil
    ) {
        self.accounts = accounts
        self.credentials = credentials
        self.store = store
        self.syncInterval = syncInterval
        self.idleSessions = idleSessions
        let pool = MailSessionPool(sessionFactory: sessionFactory, credentials: credentials)
        self.sessionPool = pool
        var syncer = FolderSyncer(store: store, sessions: pool, pageSize: pageSize)
        syncer.newMail = newMailBroadcaster
        self.syncer = syncer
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
        for task in watchTasks.values { task.cancel() }
        watchTasks.removeAll()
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

    // MARK: - NewMailSource

    public nonisolated func newMail() -> AsyncStream<[MessageSummary]> {
        newMailBroadcaster.stream()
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
            watchTasks.removeValue(forKey: id)?.cancel()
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
                // After a sync the inbox is known; starts once.
                await self.startWatching(id)
                try? await Task.sleep(for: interval)
            }
        }
    }

    // MARK: - IDLE

    /// IDLE is re-issued before this, well under the 29 minutes RFC 2177 allows.
    static let idleTimeout = Duration.seconds(25 * 60)
    /// Wait after a failed IDLE connection, doubling per failure up to `idleMaxRetryDelay`.
    static let idleRetryDelay = Duration.seconds(30)
    static let idleMaxRetryDelay = Duration.seconds(15 * 60)

    private func startWatching(_ id: UUID) {
        guard isStarted, let factory = idleSessions, watchTasks[id] == nil else { return }
        watchTasks[id] = Task { [weak self] in
            await self?.watchInbox(id, factory: factory)
        }
    }

    /// Waits in the account's inbox with IDLE (NOOP polling on servers without it) and syncs
    /// the inbox whenever the server reports a change. Until the first sync has stored the
    /// folder list there is no inbox to watch; it looks again after `idleRetryDelay`.
    private func watchInbox(_ id: UUID, factory: any IMAPWriteSessionFactory) async {
        var session: (any IMAPWriteSession)?
        var retryDelay = Self.idleRetryDelay
        while !Task.isCancelled {
            guard let account = knownAccounts[id] else { break }
            let folders = (try? await store.storedFolders(accountID: id)) ?? []
            guard let inbox = folders.first(where: { $0.folder.role == .inbox && $0.folder.isSelectable })?.folder.path
            else {
                try? await Task.sleep(for: Self.idleRetryDelay)
                continue
            }
            do {
                let current: any IMAPWriteSession
                if let session {
                    current = session
                } else {
                    let credential = try await credentials.validCredential(for: account)
                    current = try await factory.connectForWriting(account: account, credential: credential)
                    session = current
                }
                // A cancelled watcher logs out, which ends the IDLE that is waiting.
                let start = ContinuousClock.now
                let changed = try await withTaskCancellationHandler {
                    try await current.idle(in: inbox, timeout: Self.idleTimeout)
                } onCancel: {
                    Task { await current.logout() }
                }
                retryDelay = Self.idleRetryDelay
                if changed, !Task.isCancelled {
                    await refreshFolders(accountID: id, paths: [inbox])
                } else if ContinuousClock.now - start < .seconds(1) {
                    // A server that ends IDLE right away must not turn this into a busy loop.
                    try? await Task.sleep(for: .seconds(1))
                }
            } catch {
                if let session { await session.logout() }
                session = nil
                guard !Task.isCancelled else { break }
                try? await Task.sleep(for: retryDelay)
                retryDelay = min(retryDelay * 2, Self.idleMaxRetryDelay)
            }
        }
        if let session { await session.logout() }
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
