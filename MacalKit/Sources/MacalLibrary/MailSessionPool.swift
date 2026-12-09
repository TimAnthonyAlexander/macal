import Foundation
import MacalCore
import MacalIMAP

/// At most one live IMAP session per account, shared by the sync engine and the library's
/// body downloads. Sessions are reused across calls, replaced when the account's settings
/// change, and reconnected once when a reused session turns out to be dead.
public actor MailSessionPool {
    private struct Entry: Sendable {
        var account: MailAccount
        var session: any IMAPSession
        var generation: Int
    }

    private let factory: any IMAPSessionFactory
    private let credentials: any CredentialProvider
    private var entries: [UUID: Entry] = [:]
    private var connecting: [UUID: Task<Entry, any Error>] = [:]
    /// Bumped by `remove`/`logoutAll` so a connect that finishes afterwards is discarded.
    private var epochs: [UUID: Int] = [:]
    private var generation = 0

    public init(sessionFactory: any IMAPSessionFactory, credentials: any CredentialProvider) {
        self.factory = sessionFactory
        self.credentials = credentials
    }

    /// Runs `body` on the account's session. A connection-level failure drops the session; if
    /// the session was reused from an earlier call, `body` is retried once on a fresh one.
    func withSession<T: Sendable>(
        _ account: MailAccount,
        _ body: @Sendable (any IMAPSession) async throws -> T
    ) async throws -> T {
        let (entry, reused) = try await entry(for: account)
        do {
            return try await body(entry.session)
        } catch {
            guard Self.isConnectionFailure(error) else { throw error }
            invalidate(account.id, generation: entry.generation)
            guard reused, !(error is CancellationError), !Task.isCancelled else { throw error }
        }
        let (fresh, _) = try await self.entry(for: account)
        do {
            return try await body(fresh.session)
        } catch {
            if Self.isConnectionFailure(error) { invalidate(account.id, generation: fresh.generation) }
            throw error
        }
    }

    /// Logs out and forgets the account's session; a connect in flight is discarded.
    func remove(accountID: UUID) async {
        epochs[accountID, default: 0] += 1
        connecting[accountID] = nil
        if let entry = entries.removeValue(forKey: accountID) {
            await entry.session.logout()
        }
    }

    func logoutAll() async {
        for id in Set(entries.keys).union(connecting.keys) {
            await remove(accountID: id)
        }
    }

    var liveSessionCount: Int { entries.count }

    // MARK: - Private

    private func entry(for account: MailAccount) async throws -> (Entry, reused: Bool) {
        let id = account.id
        if let entry = entries[id] {
            if entry.account == account { return (entry, true) }
            // Settings changed (host, username, auth): the old session is for the old settings.
            entries[id] = nil
            let stale = entry.session
            Task { await stale.logout() }
        }
        if let running = connecting[id] {
            return (try await running.value, false)
        }
        let epoch = epochs[id, default: 0]
        let factory = self.factory
        let credentials = self.credentials
        let task = Task<Entry, any Error> {
            do {
                let credential = try await credentials.validCredential(for: account)
                let session = try await factory.connect(account: account, credential: credential)
                return try await self.adopt(session, for: account, epoch: epoch)
            } catch {
                self.connectFailed(id, epoch: epoch)
                throw error
            }
        }
        connecting[id] = task
        return (try await task.value, false)
    }

    private func adopt(_ session: any IMAPSession, for account: MailAccount, epoch: Int) async throws -> Entry {
        guard epochs[account.id, default: 0] == epoch else {
            await session.logout()
            throw CancellationError()
        }
        generation += 1
        let entry = Entry(account: account, session: session, generation: generation)
        entries[account.id] = entry
        connecting[account.id] = nil
        return entry
    }

    private func connectFailed(_ id: UUID, epoch: Int) {
        if epochs[id, default: 0] == epoch { connecting[id] = nil }
    }

    private func invalidate(_ id: UUID, generation: Int) {
        guard let entry = entries[id], entry.generation == generation else { return }
        entries[id] = nil
        let session = entry.session
        Task { await session.logout() }
    }

    /// Errors after which the connection's state is unknown or dead. A command the server
    /// refused (NO/BAD) and credential errors leave the session usable.
    static func isConnectionFailure(_ error: any Error) -> Bool {
        switch error {
        case let error as IMAPError:
            switch error {
            case .commandFailed, .authenticationFailed: false
            default: true
            }
        default:
            true
        }
    }
}
