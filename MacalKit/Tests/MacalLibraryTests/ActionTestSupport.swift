import Foundation
import MacalCore
import MacalIMAP
import Synchronization
@testable import MacalLibrary

// MARK: - Fake write server

enum WriteCall: Sendable, Equatable {
    case store(FlagChange, uids: [UInt32], folder: String)
    case move(uids: [UInt32], from: String, to: String)
    case expunge(uids: [UInt32], folder: String)
    case append(folder: String, flags: MessageFlags)
    case search(messageID: String, folder: String)
}

/// Records write commands instead of running them. Never talks to a network.
final class FakeWriteServer: IMAPWriteSessionFactory {
    typealias Hook = @Sendable (UUID, WriteCall) async -> Void

    struct State {
        var calls: [(accountID: UUID, call: WriteCall)] = []
        /// UIDVALIDITY that STATUS reports, per folder path. Default 1.
        var uidValidity: [String: UInt32] = [:]
        /// Returns the error a write command fails with, or nil.
        var failure: (@Sendable (UUID, WriteCall) -> (any Error)?)?
        var appended: [Data] = []
        var connectCount: [UUID: Int] = [:]
        /// Whether the fake advertises UIDPLUS (APPENDUID, UID EXPUNGE).
        var uidPlus = true
        /// The UID the next APPEND reports (with UIDPLUS); counts up.
        var nextAppendUID: UInt32 = 40
        /// What a Message-ID search finds, keyed by "<folder>|<message-id>".
        var searchResults: [String: [UInt32]] = [:]
        /// How many IDLE calls report a change before IDLE waits quietly.
        var idleChanges = 0
        var idledFolders: [String] = []
    }

    let state = Mutex(State())
    /// Runs inside every write command, before it succeeds or fails.
    let hook = Mutex<Hook?>(nil)

    func calls(_ accountID: UUID? = nil) -> [WriteCall] {
        state.withLock { state in
            state.calls.filter { accountID == nil || $0.accountID == accountID }.map(\.call)
        }
    }

    func setFailure(_ failure: (@Sendable (UUID, WriteCall) -> (any Error)?)?) {
        state.withLock { $0.failure = failure }
    }

    func setHook(_ hook: Hook?) {
        self.hook.withLock { $0 = hook }
    }

    func connectForWriting(account: MailAccount, credential: Credential) async throws -> any IMAPWriteSession {
        state.withLock { $0.connectCount[account.id, default: 0] += 1 }
        return FakeWriteSession(accountID: account.id, server: self)
    }

    fileprivate func record(_ accountID: UUID, _ call: WriteCall) async throws {
        let hook = self.hook.withLock { $0 }
        await hook?(accountID, call)
        let failure = state.withLock { state -> (any Error)? in
            state.calls.append((accountID, call))
            return state.failure?(accountID, call)
        }
        if let failure { throw failure }
    }
}

struct FakeWriteSession: IMAPWriteSession {
    let accountID: UUID
    let server: FakeWriteServer

    func listFolders() async throws -> [MailFolder] { [] }

    func status(of folderPath: String) async throws -> FolderStatus {
        let validity = server.state.withLock { $0.uidValidity[folderPath] ?? 1 }
        return FolderStatus(uidValidity: validity, uidNext: 100, messageCount: 0, unseenCount: 0)
    }

    func fetchSummaries(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [MessageSummary] { [] }
    func fetchFlags(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags] { [:] }
    func searchUnseen(in folderPath: String) async throws -> [UInt32] { [] }

    func fetchRawMessage(in folderPath: String, uid: UInt32) async throws -> Data {
        throw IMAPError.commandFailed(command: "UID FETCH", message: "not in the fake")
    }

    func logout() async {}

    func store(_ change: FlagChange, uids: [UInt32], in folderPath: String) async throws {
        try await server.record(accountID, .store(change, uids: uids.sorted(), folder: folderPath))
    }

    func move(uids: [UInt32], from folderPath: String, to destinationPath: String) async throws {
        try await server.record(accountID, .move(uids: uids.sorted(), from: folderPath, to: destinationPath))
    }

    func expunge(uids: [UInt32], in folderPath: String) async throws {
        try await server.record(accountID, .expunge(uids: uids.sorted(), folder: folderPath))
    }

    func append(_ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?) async throws -> UInt32? {
        try await server.record(accountID, .append(folder: folderPath, flags: flags))
        server.state.withLock { $0.appended.append(rawMessage) }
        return nil
    }

    func createFolder(_ path: String) async throws {
        throw IMAPError.commandFailed(command: "CREATE", message: "not in the fake")
    }

    func deleteFolder(_ path: String) async throws {
        throw IMAPError.commandFailed(command: "DELETE", message: "not in the fake")
    }

    /// Returns true as soon as `idleChanges` is above zero (counting it down), like a server
    /// reporting a change; false after the timeout. Records the folder in `idledFolders`.
    func idle(in folderPath: String, timeout: Duration) async throws -> Bool {
        server.state.withLock { $0.idledFolders.append(folderPath) }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let changed = server.state.withLock { state -> Bool in
                guard state.idleChanges > 0 else { return false }
                state.idleChanges -= 1
                return true
            }
            if changed { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

extension FakeWriteSession: IMAPDraftSession {
    func supportsUIDPlus() async -> Bool {
        server.state.withLock { $0.uidPlus }
    }

    func appendReportingUID(
        _ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?
    ) async throws -> (uidValidity: UInt32, uid: UInt32)? {
        try await server.record(accountID, .append(folder: folderPath, flags: flags))
        return server.state.withLock { state -> (uidValidity: UInt32, uid: UInt32)? in
            state.appended.append(rawMessage)
            guard state.uidPlus else { return nil }
            defer { state.nextAppendUID += 1 }
            return (state.uidValidity[folderPath] ?? 1, state.nextAppendUID)
        }
    }

    func uidValidity(of folderPath: String) async throws -> UInt32 {
        server.state.withLock { $0.uidValidity[folderPath] ?? 1 }
    }

    func uids(withMessageID messageID: String, in folderPath: String) async throws -> [UInt32] {
        try await server.record(accountID, .search(messageID: messageID, folder: folderPath))
        return server.state.withLock { $0.searchResults["\(folderPath)|\(messageID)"] ?? [] }
    }
}

// MARK: - Fake senders

/// A `MailSender` that records calls and never sends anything.
final class FakeSender: MailSender {
    struct Sent: Sendable {
        var raw: Data
        var from: String
        var recipients: [String]
        var accountID: UUID
    }

    let sent = Mutex<[Sent]>([])
    /// Thrown from `send` when set.
    let error = Mutex<(any Error)?>(nil)

    init(failingWith error: (any Error)? = nil) {
        self.error.withLock { $0 = error }
    }

    var count: Int { sent.withLock { $0.count } }

    func verify(account: MailAccount, credential: Credential) async throws {}

    func send(rawMessage: Data, from: String, recipients: [String], account: MailAccount, credential: Credential) async throws {
        sent.withLock { $0.append(Sent(raw: rawMessage, from: from, recipients: recipients, accountID: account.id)) }
        if let error = error.withLock({ $0 }) { throw error }
    }
}

// MARK: - Fake refresher

final class RecordingRefresher: MailFolderRefresher {
    let calls = Mutex<[(UUID, [String])]>([])

    func refreshFolders(accountID: UUID, paths: [String]) async {
        calls.withLock { $0.append((accountID, paths)) }
    }

    func paths(_ accountID: UUID) -> Set<String> {
        calls.withLock { Set($0.filter { $0.0 == accountID }.flatMap(\.1)) }
    }
}

// MARK: - Helpers

/// Polls `condition` until it holds or about two seconds passed.
func waitUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

func makeGmailAccount() -> MailAccount {
    MailAccount(
        displayName: "Gmail", emailAddress: "me@gmail.com", username: "me@gmail.com", auth: .password,
        imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls)
    )
}

func makeMicrosoftAccount() -> MailAccount {
    MailAccount(
        displayName: "Outlook", emailAddress: "me@outlook.test", username: "me@outlook.test", auth: .microsoftOAuth,
        imap: ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp.office365.com", port: 587, security: .startTLS)
    )
}

func testCredential(for account: MailAccount) -> Credential {
    switch account.auth {
    case .password: .password("secret")
    case .microsoftOAuth:
        .oauth(OAuthTokens(accessToken: "access", refreshToken: "refresh", expiresAt: Date().addingTimeInterval(86_400)))
    }
}

extension MailStore {
    func messages(_ accountID: UUID, _ path: String) async throws -> [MessageSummary] {
        try await dbPool.read { db in try MailStore.fetchMessages(db, accountID: accountID, path: path, limit: 10_000) }
    }

    /// Sets a folder's unseen count the way a sync does (STATUS), keeping UIDVALIDITY 1.
    func setUnseenCount(_ count: Int, accountID: UUID, path: String) async throws {
        _ = try await beginFolderSync(
            accountID: accountID, path: path,
            status: FolderStatus(uidValidity: 1, uidNext: 1_000, messageCount: 0, unseenCount: count))
    }

    func unseenCount(_ accountID: UUID, _ path: String) async throws -> Int? {
        try await folder(accountID: accountID, path: path)?.unseenCount
    }
}
