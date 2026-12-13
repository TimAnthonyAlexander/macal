import Foundation
import MacalCore

/// Syncs single folders on request, e.g. the destination of a move. `DefaultMailSyncEngine`
/// implements it.
public protocol MailFolderRefresher: Sendable {
    func refreshFolders(accountID: UUID, paths: [String]) async
}

public enum MailActionError: Error, Sendable, Hashable, LocalizedError {
    /// The action needs a folder the account does not have (e.g. no Archive), or cannot be
    /// done from the message's folder.
    case unavailable(MessageAction)
    /// The folder's UIDVALIDITY on the server differs from the cached one, so the cached UIDs
    /// may name other messages. Nothing was changed; the next sync refreshes the folder.
    case folderChanged(path: String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "This action is not available for this message."
        case .folderChanged: "The folder changed on the server. Nothing was changed; try again after the next sync."
        }
    }
}

/// Provider behavior that differs from plain IMAP.
enum ProviderQuirks {
    static func isGmail(_ account: MailAccount) -> Bool {
        let host = account.imap.host.lowercased()
        return host == "imap.gmail.com" || host == "imap.googlemail.com"
    }
}

/// `MailActions` on the `MailStore` and one IMAP write session per account.
///
/// `perform` groups the messages by account and folder, changes the store first (flags
/// change in place; moved and deleted rows leave their folder at once and show up in the
/// destination after its sync, which starts right after the server change), then runs one
/// server command per group. Groups of different accounts run concurrently. When the server
/// refuses a group, it and the account's groups after it are rolled back in the store, the
/// other accounts finish, and the first error is thrown. When the server cannot be reached,
/// the groups stay applied and are retried in the background until it answers.
public final class DefaultMailActions: MailActions {
    private let store: MailStore
    private let accounts: any AccountRepository
    private let writeSessions: MailWriteSessionPool
    private let refresher: (any MailFolderRefresher)?
    private let retryDelay: Duration
    private let maxRetryDelay: Duration

    /// - Parameters:
    ///   - refresher: Syncs affected folders after each action (pass the sync engine).
    ///   - retryDelay: First wait before an action is sent again to an unreachable server.
    ///   - maxRetryDelay: The wait doubles per attempt up to this.
    public init(
        store: MailStore, accounts: any AccountRepository, writeSessions: MailWriteSessionPool,
        refresher: (any MailFolderRefresher)?,
        retryDelay: Duration = .seconds(15), maxRetryDelay: Duration = .seconds(300)
    ) {
        self.store = store
        self.accounts = accounts
        self.writeSessions = writeSessions
        self.refresher = refresher
        self.retryDelay = retryDelay
        self.maxRetryDelay = maxRetryDelay
    }

    // MARK: - MailActions

    public func canPerform(_ action: MessageAction, on message: MessageSummary) -> Bool {
        if Self.flagChange(for: action) != nil { return true }
        guard let account = try? accounts.allAccounts().first(where: { $0.id == message.accountID }),
              let folders = try? store.dbPool.read({ db in
                  try MailStore.fetchFolders(db, accountID: message.accountID)
              })
        else { return false }
        if case .operation = Self.resolve(action, from: message.folderPath, folders: folders, isGmail: ProviderQuirks.isGmail(account)) {
            return true
        }
        return false
    }

    public func perform(_ action: MessageAction, on messages: [MessageSummary]) async throws {
        let plans = try await plan(action, for: messages)
        guard !plans.isEmpty else { return }

        // Local first, so the UI updates before any network round trip.
        var started: [[StartedGroup]] = []
        do {
            for plan in plans {
                var groups: [StartedGroup] = []
                for group in plan.groups {
                    groups.append(try await begin(group))
                }
                started.append(groups)
            }
        } catch {
            for groups in started {
                for group in groups { try? await finish(group, succeeded: false) }
            }
            throw error
        }

        let accountsAndGroups = zip(plans.map(\.account), started).map { ($0, $1) }
        let errors = await withTaskGroup(of: (any Error)?.self) { taskGroup in
            for (account, groups) in accountsAndGroups {
                taskGroup.addTask { await self.run(groups, account: account) }
            }
            var errors: [any Error] = []
            for await error in taskGroup {
                if let error { errors.append(error) }
            }
            return errors
        }
        if let first = errors.first { throw first }
    }

    // MARK: - Planning

    enum Operation: Sendable, Hashable {
        case store(FlagChange)
        case move(to: String)
        case expunge
    }

    enum Resolution: Sendable, Hashable {
        case operation(Operation)
        /// Nothing to do (e.g. archiving a message that is already in the Archive).
        case noOp
        /// Not possible (folder missing, or not allowed from this folder).
        case unavailable
    }

    struct Group: Sendable {
        var accountID: UUID
        var folderPath: String
        var uidValidity: UInt32
        var operation: Operation
        var messages: [MessageSummary]
    }

    struct AccountPlan: Sendable {
        var account: MailAccount
        var groups: [Group]
    }

    enum StartedGroup: Sendable {
        case flags(Group, FlagChangeRecord)
        case removal(Group, [RemovedMessage])

        var group: Group {
            switch self {
            case .flags(let group, _), .removal(let group, _): group
            }
        }

        /// UIDs of the messages that were in the store, i.e. the ones sent to the server.
        var uids: [UInt32] {
            switch self {
            case .flags(_, let record): record.previous.map(\.uid)
            case .removal(_, let removed): removed.map(\.summary.uid)
            }
        }
    }

    static func flagChange(for action: MessageAction) -> FlagChange? {
        switch action {
        case .markRead: .add(.seen)
        case .markUnread: .remove(.seen)
        case .flag: .add(.flagged)
        case .unflag: .remove(.flagged)
        case .archive, .moveToTrash, .moveToJunk, .moveToInbox, .move: nil
        }
    }

    /// What `action` means for a message in `sourcePath`, given the account's folders.
    static func resolve(_ action: MessageAction, from sourcePath: String, folders: [MailFolder], isGmail: Bool) -> Resolution {
        if let change = flagChange(for: action) { return .operation(.store(change)) }
        guard let source = folders.first(where: { $0.path == sourcePath }) else { return .unavailable }
        func folder(_ role: FolderRole) -> MailFolder? {
            folders.first { $0.role == role && $0.isSelectable }
        }
        func move(to target: MailFolder?) -> Resolution {
            guard let target, target.isSelectable else { return .unavailable }
            return target.path == source.path ? .noOp : .operation(.move(to: target.path))
        }
        // Gmail's All Mail holds every message. Moving out of it would expunge there, which
        // Gmail may turn into a delete, so only Trash (which Gmail handles) is allowed.
        let inGmailAllMail = isGmail && source.role == .all

        switch action {
        case .markRead, .markUnread, .flag, .unflag:
            return .unavailable  // handled above
        case .archive:
            if inGmailAllMail { return .noOp }
            // Gmail has no Archive folder: archiving removes the Inbox label, i.e. a move to All Mail.
            return move(to: folder(.archive) ?? (isGmail ? folder(.all) : nil))
        case .moveToTrash:
            guard let trash = folder(.trash) else { return .unavailable }
            return trash.path == source.path ? .operation(.expunge) : .operation(.move(to: trash.path))
        case .moveToJunk:
            if inGmailAllMail { return .unavailable }
            return move(to: folder(.junk))
        case .moveToInbox:
            if inGmailAllMail { return .unavailable }
            return move(to: folder(.inbox))
        case .move(let path):
            if inGmailAllMail { return .unavailable }
            return move(to: folders.first { $0.path == path })
        }
    }

    /// Validates every message before anything changes: an unavailable action for any
    /// message fails the whole call. No-ops are dropped.
    private func plan(_ action: MessageAction, for messages: [MessageSummary]) async throws -> [AccountPlan] {
        guard !messages.isEmpty else { return [] }
        let known = try accounts.allAccounts()
        var plans: [AccountPlan] = []
        for (accountID, accountMessages) in Dictionary(grouping: messages, by: \.accountID) {
            guard let account = known.first(where: { $0.id == accountID }) else {
                throw MailLibraryError.accountNotFound(accountID)
            }
            let folders = try await store.storedFolders(accountID: accountID)
            let isGmail = ProviderQuirks.isGmail(account)
            var groups: [Group] = []
            for (path, folderMessages) in Dictionary(grouping: accountMessages, by: \.folderPath) {
                guard let stored = folders.first(where: { $0.folder.path == path }),
                      let uidValidity = stored.uidValidity
                else { throw MailLibraryError.messageUnavailable }
                switch Self.resolve(action, from: path, folders: folders.map(\.folder), isGmail: isGmail) {
                case .noOp:
                    continue
                case .unavailable:
                    throw MailActionError.unavailable(action)
                case .operation(let operation):
                    // Summaries from before a UIDVALIDITY change name UIDs that no longer exist.
                    let current = folderMessages.filter { $0.uidValidity == uidValidity }
                    guard !current.isEmpty else { throw MailLibraryError.messageUnavailable }
                    groups.append(Group(
                        accountID: accountID, folderPath: path, uidValidity: uidValidity,
                        operation: operation, messages: current
                    ))
                }
            }
            if !groups.isEmpty {
                plans.append(AccountPlan(account: account, groups: groups.sorted { $0.folderPath < $1.folderPath }))
            }
        }
        return plans.sorted { $0.account.id.uuidString < $1.account.id.uuidString }
    }

    // MARK: - Running

    private func begin(_ group: Group) async throws -> StartedGroup {
        switch group.operation {
        case .store(let change):
            .flags(group, try await store.beginFlagChange(change, of: group.messages))
        case .move, .expunge:
            .removal(group, try await store.beginRemoval(of: group.messages))
        }
    }

    private func finish(_ started: StartedGroup, succeeded: Bool) async throws {
        switch started {
        case .flags(_, let record): try await store.finishFlagChange(record, succeeded: succeeded)
        case .removal(_, let removed): try await store.finishRemoval(removed, succeeded: succeeded)
        }
    }

    /// Runs an account's groups in order. Returns the first error, after rolling back the
    /// failed group and every group after it.
    ///
    /// When the server cannot be reached (connection refused, timed out or dropped), nothing
    /// is rolled back: the groups stay applied in the store, hidden from sync, and are sent
    /// again in the background until the server answers (`retryUntilReachable`). Rolling back
    /// there brought deleted mail back whenever a server was briefly unreachable.
    private func run(_ groups: [StartedGroup], account: MailAccount) async -> (any Error)? {
        var failure: (any Error)?
        for (index, started) in groups.enumerated() {
            if failure != nil {
                try? await finish(started, succeeded: false)
                continue
            }
            do {
                try await execute(started, account: account)
                try? await finish(started, succeeded: true)
            } catch {
                if Self.isUnreachable(error) {
                    let remaining = Array(groups[index...])
                    Task { await self.retryUntilReachable(remaining, account: account, all: groups) }
                    return nil
                }
                failure = error
                try? await finish(started, succeeded: false)
            }
        }
        refresh(groups, account: account)
        return failure
    }

    /// Sends `groups` again after `retryDelay`, doubling up to `maxRetryDelay`, for as long as
    /// the server stays unreachable. A refusal from the server rolls back the group and the
    /// ones after it, as in `run`.
    private func retryUntilReachable(_ groups: [StartedGroup], account: MailAccount, all: [StartedGroup]) async {
        var remaining = groups[...]
        var delay = retryDelay
        while let started = remaining.first {
            try? await Task.sleep(for: delay)
            do {
                try await execute(started, account: account)
                try? await finish(started, succeeded: true)
                remaining = remaining.dropFirst()
                delay = retryDelay
            } catch where Self.isUnreachable(error) {
                delay = min(delay * 2, maxRetryDelay)
            } catch {
                for rest in remaining { try? await finish(rest, succeeded: false) }
                break
            }
        }
        refresh(all, account: account)
    }

    /// The server could not be reached or the connection died; the command may not have run.
    static func isUnreachable(_ error: any Error) -> Bool {
        guard !(error is CancellationError), !(error is MailActionError) else { return false }
        return MailSessionPool.isConnectionFailure(error)
    }

    private func refresh(_ groups: [StartedGroup], account: MailAccount) {
        // Sync what changed (or may have changed, after a failure) so the store matches the
        // server: the sources for flags and unseen counts, the destinations for moved rows.
        var paths: [String] = []
        for started in groups {
            paths.append(started.group.folderPath)
            if case .move(let destination) = started.group.operation { paths.append(destination) }
        }
        if let refresher {
            let accountID = account.id
            Task { await refresher.refreshFolders(accountID: accountID, paths: paths) }
        }
    }

    private func execute(_ started: StartedGroup, account: MailAccount) async throws {
        let uids = started.uids
        guard !uids.isEmpty else { return }
        let group = started.group
        try await writeSessions.withSession(account) { session in
            // The cached UIDs are only meaningful under the cached UIDVALIDITY.
            let status = try await session.status(of: group.folderPath)
            guard status.uidValidity == group.uidValidity else {
                throw MailActionError.folderChanged(path: group.folderPath)
            }
            switch group.operation {
            case .store(let change):
                try await session.store(change, uids: uids, in: group.folderPath)
            case .move(let destination):
                try await session.move(uids: uids, from: group.folderPath, to: destination)
            case .expunge:
                try await session.expunge(uids: uids, in: group.folderPath)
            }
        }
    }
}
