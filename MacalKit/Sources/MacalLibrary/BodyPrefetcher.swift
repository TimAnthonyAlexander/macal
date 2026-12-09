import Dispatch
import Foundation
import MacalCore
import MacalIMAP
import Network
import Synchronization

/// Whether downloads nobody asked for may run now.
public protocol NetworkConditions: Sendable {
    /// True on a network that is up and neither expensive (cellular, a hotspot) nor
    /// constrained (Low Data Mode).
    var allowsBackgroundDownloads: Bool { get }
}

/// `NetworkConditions` from `NWPathMonitor`. False until the first path update arrives.
public final class NetworkPathMonitor: NetworkConditions, @unchecked Sendable {
    // `NWPathMonitor` is thread-safe but not marked Sendable; it is only started and
    // cancelled here, and the flag it writes is behind a Mutex.
    private let monitor = NWPathMonitor()
    private let allows = Mutex(false)

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let allowed = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            self?.allows.withLock { $0 = allowed }
        }
        monitor.start(queue: DispatchQueue(label: "de.timanthonyalexander.Macal.network-path", qos: .utility))
    }

    deinit {
        monitor.cancel()
    }

    public var allowsBackgroundDownloads: Bool {
        allows.withLock { $0 }
    }
}

/// Downloads the bodies of the cached window (the newest `perFolder` messages of every
/// folder) in the background after a sync, and indexes them for search. Runs at background
/// priority outside the account's sync queue, one BODY.PEEK fetch per session call, so a sync
/// waits at most for one message. Only while `NetworkConditions` allows it.
actor BodyPrefetcher {
    private let store: MailStore
    private let sessions: MailSessionPool
    private let network: any NetworkConditions
    private let perFolder: Int
    private var running: [UUID: Task<Void, Never>] = [:]

    init(store: MailStore, sessions: MailSessionPool, network: any NetworkConditions, perFolder: Int) {
        self.store = store
        self.sessions = sessions
        self.network = network
        self.perFolder = perFolder
    }

    /// Starts a round for the account unless one is running.
    func schedule(_ account: MailAccount) {
        guard running[account.id] == nil, network.allowsBackgroundDownloads else { return }
        running[account.id] = Task.detached(priority: .background) { [self] in
            await prefetch(account)
            await finished(account.id)
        }
    }

    func cancel(accountID: UUID) {
        running.removeValue(forKey: accountID)?.cancel()
    }

    func cancelAll() async {
        let tasks = Array(running.values)
        running.removeAll()
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    /// Waits for the account's running round, if any. For tests.
    func waitUntilIdle(accountID: UUID) async {
        await running[accountID]?.value
    }

    private func finished(_ id: UUID) {
        running[id] = nil
    }

    /// One round: index bodies already on disk but not in the index, then download the
    /// missing bodies of the window, newest first per folder. Stops when cancelled, when the
    /// network stops allowing it, or on a connection or credential error (the next sync
    /// starts another round). A message the server refuses (gone meanwhile) is skipped.
    nonisolated func prefetch(_ account: MailAccount) async {
        _ = try? await store.indexMissingBodies()
        guard let pending = try? await store.messagesLackingBody(accountID: account.id, perFolder: perFolder) else {
            return
        }
        for message in pending {
            guard !Task.isCancelled, network.allowsBackgroundDownloads else { return }
            let path = message.folderPath
            let uid = message.uid
            do {
                let raw = try await sessions.withSession(account) { session in
                    try await session.fetchRawMessage(in: path, uid: uid)
                }
                try await store.storeRawBody(raw, for: message)
            } catch IMAPError.commandFailed {
                continue
            } catch {
                return
            }
        }
    }
}
