import Foundation
import MacalCore

/// At most one IMAP write session per account, used by `DefaultMailActions` and
/// `DefaultMailOutbox` (sent copies).
///
/// Separate from `MailSessionPool` on purpose: the read sessions stay read-only (EXAMINE,
/// BODY.PEEK), and a user's action never waits behind a long folder sync on the same
/// connection. The write session is opened on first use and kept for later actions;
/// commands on it run one at a time.
public actor MailWriteSessionPool {
    private struct Entry: Sendable {
        var account: MailAccount
        var session: any IMAPWriteSession
        var generation: Int
    }

    private let factory: any IMAPWriteSessionFactory
    private let credentials: any CredentialProvider
    private var entries: [UUID: Entry] = [:]
    private var connecting: [UUID: Task<Entry, any Error>] = [:]
    private var generation = 0

    public init(sessionFactory: any IMAPWriteSessionFactory, credentials: any CredentialProvider) {
        self.factory = sessionFactory
        self.credentials = credentials
    }

    /// Runs `body` on the account's write session. A connection-level failure drops the
    /// session; if it was reused from an earlier call (and may simply have timed out),
    /// `body` is retried once on a fresh one.
    func withSession<T: Sendable>(
        _ account: MailAccount,
        _ body: @Sendable (any IMAPWriteSession) async throws -> T
    ) async throws -> T {
        let (entry, reused) = try await entry(for: account)
        do {
            return try await body(entry.session)
        } catch {
            guard MailSessionPool.isConnectionFailure(error) else { throw error }
            invalidate(account.id, generation: entry.generation)
            guard reused, !(error is CancellationError), !Task.isCancelled else { throw error }
        }
        let (fresh, _) = try await self.entry(for: account)
        do {
            return try await body(fresh.session)
        } catch {
            if MailSessionPool.isConnectionFailure(error) { invalidate(account.id, generation: fresh.generation) }
            throw error
        }
    }

    /// Logs out every write session.
    public func logoutAll() async {
        connecting.removeAll()
        let sessions = entries.values.map(\.session)
        entries.removeAll()
        for session in sessions { await session.logout() }
    }

    var liveSessionCount: Int { entries.count }

    // MARK: - Private

    private func entry(for account: MailAccount) async throws -> (Entry, reused: Bool) {
        let id = account.id
        if let entry = entries[id] {
            if entry.account == account { return (entry, true) }
            entries[id] = nil
            let stale = entry.session
            Task { await stale.logout() }
        }
        if let running = connecting[id] {
            return (try await running.value, false)
        }
        let factory = self.factory
        let credentials = self.credentials
        let task = Task<Entry, any Error> {
            do {
                let credential = try await credentials.validCredential(for: account)
                let session = try await factory.connectForWriting(account: account, credential: credential)
                return self.adopt(session, for: account)
            } catch {
                self.connectFailed(id)
                throw error
            }
        }
        connecting[id] = task
        return (try await task.value, false)
    }

    private func adopt(_ session: any IMAPWriteSession, for account: MailAccount) -> Entry {
        generation += 1
        let entry = Entry(account: account, session: session, generation: generation)
        entries[account.id] = entry
        connecting[account.id] = nil
        return entry
    }

    private func connectFailed(_ id: UUID) {
        connecting[id] = nil
    }

    private func invalidate(_ id: UUID, generation: Int) {
        guard let entry = entries[id], entry.generation == generation else { return }
        entries[id] = nil
        let session = entry.session
        Task { await session.logout() }
    }
}
