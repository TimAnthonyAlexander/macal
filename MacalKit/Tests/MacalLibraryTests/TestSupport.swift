import Foundation
import MacalCore
import MacalIMAP
import Synchronization
@testable import MacalLibrary

// MARK: - Temporary store

/// A store in a fresh temporary directory, deleted when `body` returns.
func withTemporaryStore(_ body: (MailStore) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "macal-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try MailStore(directory: directory)
    try await body(store)
}

// MARK: - Builders

func makeFolder(_ accountID: UUID, _ path: String, role: FolderRole = .none, selectable: Bool = true) -> MailFolder {
    MailFolder(
        accountID: accountID, path: path, displayName: path.components(separatedBy: "/").last ?? path,
        delimiter: "/", role: role, isSelectable: selectable
    )
}

func makeSummary(
    _ accountID: UUID, _ path: String, uidValidity: UInt32 = 1, uid: UInt32,
    date: Date? = nil, flags: MessageFlags = [], subject: String? = nil
) -> MessageSummary {
    MessageSummary(
        accountID: accountID, folderPath: path, uidValidity: uidValidity, uid: uid,
        messageID: "\(uid)@example.test", subject: subject ?? "Message \(uid)",
        from: [EmailAddress(name: "Sender \(uid)", address: "sender\(uid)@example.test")],
        to: [EmailAddress(name: nil, address: "me@example.test")], cc: [],
        date: date ?? Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(uid) * 60),
        flags: flags, size: 1_000 + Int(uid), hasAttachments: false
    )
}

func makeAccount(_ name: String) -> MailAccount {
    MailAccount(
        displayName: name, emailAddress: "\(name)@example.test", username: "\(name)@example.test",
        auth: .password,
        imap: ServerEndpoint(host: "imap.example.test", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp.example.test", port: 465, security: .tls)
    )
}

func rawMessage(subject: String, body: String) -> Data {
    Data("""
        From: Sender <sender@example.test>\r
        To: me@example.test\r
        Subject: \(subject)\r
        Message-ID: <raw@example.test>\r
        Date: Tue, 08 Dec 2026 10:00:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        \(body)\r

        """.utf8)
}

/// Seeds a folder in the store with `summaries` and a window covering them.
func seed(_ store: MailStore, folders: [MailFolder], uidValidity: UInt32 = 1, summaries: [MessageSummary]) async throws {
    for (accountID, accountFolders) in Dictionary(grouping: folders, by: \.accountID) {
        try await store.replaceFolders(accountID: accountID, with: accountFolders)
        for folder in accountFolders {
            let mine = summaries.filter { $0.accountID == accountID && $0.folderPath == folder.path }
            let highest = mine.map(\.uid).max() ?? 0
            _ = try await store.beginFolderSync(
                accountID: accountID, path: folder.path,
                status: FolderStatus(uidValidity: uidValidity, uidNext: highest + 1, messageCount: mine.count, unseenCount: 0)
            )
            try await store.applySync(
                accountID: accountID, path: folder.path, uidValidity: uidValidity, upserting: mine,
                highestSyncedUID: highest, lowestSyncedUID: 1
            )
        }
    }
}

/// The first value of `stream` that satisfies `predicate`.
func firstValue<T: Sendable>(of stream: AsyncStream<T>, where predicate: (T) -> Bool) async -> T? {
    for await value in stream where predicate(value) { return value }
    return nil
}

// MARK: - In-memory repositories

final class InMemoryAccountRepository: AccountRepository {
    private let accounts: Mutex<[MailAccount]>

    init(_ accounts: [MailAccount] = []) { self.accounts = Mutex(accounts) }

    func allAccounts() throws -> [MailAccount] { accounts.withLock { $0 } }

    func save(_ account: MailAccount) throws {
        accounts.withLock { list in
            if let index = list.firstIndex(where: { $0.id == account.id }) { list[index] = account } else { list.append(account) }
        }
    }

    func delete(id: UUID) throws { accounts.withLock { $0.removeAll { $0.id == id } } }
}

final class InMemoryCredentialStore: CredentialStore {
    private let credentials: Mutex<[UUID: Credential]>

    init(_ credentials: [UUID: Credential] = [:]) { self.credentials = Mutex(credentials) }

    func credential(for accountID: UUID) throws -> Credential? { credentials.withLock { $0[accountID] } }
    func save(_ credential: Credential, for accountID: UUID) throws { credentials.withLock { $0[accountID] = credential } }
    func delete(for accountID: UUID) throws { credentials.withLock { $0[accountID] = nil } }
}

// MARK: - Fake IMAP server

/// An in-memory IMAP server for any number of accounts. Thread-safe; tests mutate it
/// between syncs to simulate new mail, deletions, flag changes and UIDVALIDITY changes.
final class FakeIMAPServer: IMAPSessionFactory {
    struct Folder {
        var folder: MailFolder
        var uidValidity: UInt32 = 1
        var uidNext: UInt32 = 1
        var messages: [UInt32: MessageSummary] = [:]
        var raw: [UInt32: Data] = [:]
    }

    struct State {
        var folders: [UUID: [String: Folder]] = [:]
        var rejectedAccounts: Set<UUID> = []
        var connectCount: [UUID: Int] = [:]
        var rawFetchCount = 0
        /// Ranges passed to `fetchSummaries`.
        var fetchedRanges: [(UUID, String, ClosedRange<UInt32>)] = []
        /// Ranges passed to `fetchFlags`.
        var flagRanges: [(UUID, String, ClosedRange<UInt32>)] = []
        /// Calls of `searchUnseen`.
        var unseenSearchCount = 0
        /// Sessions with a generation below this fail with `connectionClosed`.
        var minimumLiveGeneration: [UUID: Int] = [:]
        /// UIDs passed to `fetchPreviews`, per call.
        var previewRequests: [(String, [UInt32])] = []
        /// When set, `fetchPreviews` fails with this.
        var previewError: IMAPError?
        /// Folder and criteria of each `searchUIDs` call.
        var searchRequests: [(UUID, String, [IMAPSearchCriterion])] = []
        /// Folders whose `searchUIDs` fails with `commandFailed`.
        var refusedSearchFolders: Set<String> = []
        /// UIDs passed to `fetchRawMessage`, per account and folder.
        var rawFetches: [(UUID, String, UInt32)] = []
    }

    let state = Mutex(State())

    func addFolder(_ folder: MailFolder, uidValidity: UInt32 = 1) {
        state.withLock {
            $0.folders[folder.accountID, default: [:]][folder.path] = Folder(folder: folder, uidValidity: uidValidity)
        }
    }

    /// Appends messages with the next UIDs (or `uids` if given). Returns the UIDs used.
    @discardableResult
    func addMessages(
        _ accountID: UUID, _ path: String, count: Int = 1, uids: [UInt32]? = nil, raw: Data? = nil,
        flags: MessageFlags = []
    ) -> [UInt32] {
        state.withLock { state in
            guard var folder = state.folders[accountID]?[path] else { return [] }
            let assigned = uids ?? (0..<count).map { folder.uidNext + UInt32($0) }
            for uid in assigned {
                folder.messages[uid] = makeSummary(accountID, path, uidValidity: folder.uidValidity, uid: uid, flags: flags)
                if let raw { folder.raw[uid] = raw }
                folder.uidNext = max(folder.uidNext, uid + 1)
            }
            state.folders[accountID]?[path] = folder
            return assigned
        }
    }

    func deleteMessages(_ accountID: UUID, _ path: String, uids: [UInt32]) {
        state.withLock { state in
            for uid in uids { state.folders[accountID]?[path]?.messages[uid] = nil }
        }
    }

    func setFlags(_ accountID: UUID, _ path: String, uid: UInt32, _ flags: MessageFlags) {
        state.withLock { $0.folders[accountID]?[path]?.messages[uid]?.flags = flags }
    }

    func setSubject(_ accountID: UUID, _ path: String, uid: UInt32, _ subject: String) {
        state.withLock { $0.folders[accountID]?[path]?.messages[uid]?.subject = subject }
    }

    func setRaw(_ accountID: UUID, _ path: String, uid: UInt32, _ raw: Data) {
        state.withLock { $0.folders[accountID]?[path]?.raw[uid] = raw }
    }

    /// Renumbers every message under a new UIDVALIDITY, like a rebuilt mailbox.
    func changeUIDValidity(_ accountID: UUID, _ path: String, to uidValidity: UInt32) {
        state.withLock { state in
            guard var folder = state.folders[accountID]?[path] else { return }
            folder.uidValidity = uidValidity
            var renumbered: [UInt32: MessageSummary] = [:]
            for offset in 0..<folder.messages.count {
                let newUID = UInt32(offset + 1)
                renumbered[newUID] = makeSummary(accountID, path, uidValidity: uidValidity, uid: newUID)
            }
            folder.messages = renumbered
            folder.raw = [:]
            folder.uidNext = UInt32(renumbered.count + 1)
            state.folders[accountID]?[path] = folder
        }
    }

    func reject(_ accountID: UUID) { state.withLock { _ = $0.rejectedAccounts.insert(accountID) } }

    /// Makes every session opened so far fail, as if the server dropped the connections.
    func dropConnections(_ accountID: UUID) {
        state.withLock { $0.minimumLiveGeneration[accountID] = ($0.connectCount[accountID] ?? 0) + 1 }
    }

    func connectCount(_ accountID: UUID) -> Int { state.withLock { $0.connectCount[accountID] ?? 0 } }

    // MARK: IMAPSessionFactory

    func connect(account: MailAccount, credential: Credential) async throws -> any IMAPSession {
        try state.withLock { state in
            if state.rejectedAccounts.contains(account.id) {
                throw IMAPError.authenticationFailed("[AUTHENTICATIONFAILED] Invalid credentials")
            }
            state.connectCount[account.id, default: 0] += 1
            return FakeSession(accountID: account.id, generation: state.connectCount[account.id]!, server: self)
        }
    }

    fileprivate func checkLive(_ session: FakeSession) throws {
        try state.withLock { state in
            if session.generation < state.minimumLiveGeneration[session.accountID] ?? 0 {
                throw IMAPError.connectionClosed("fake connection dropped")
            }
        }
    }
}

struct FakeSession: IMAPSession {
    let accountID: UUID
    let generation: Int
    let server: FakeIMAPServer

    private func folder(_ path: String) throws -> FakeIMAPServer.Folder {
        try server.checkLive(self)
        guard let folder = server.state.withLock({ $0.folders[accountID]?[path] }) else {
            throw IMAPError.commandFailed(command: "EXAMINE", message: "Mailbox doesn't exist: \(path)")
        }
        return folder
    }

    func listFolders() async throws -> [MailFolder] {
        try server.checkLive(self)
        return server.state.withLock { Array(($0.folders[accountID] ?? [:]).values.map(\.folder)) }
    }

    func status(of folderPath: String) async throws -> FolderStatus {
        let folder = try folder(folderPath)
        return FolderStatus(
            uidValidity: folder.uidValidity, uidNext: folder.uidNext, messageCount: folder.messages.count,
            unseenCount: folder.messages.values.filter { !$0.flags.contains(.seen) }.count
        )
    }

    func fetchSummaries(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [MessageSummary] {
        let folder = try folder(folderPath)
        server.state.withLock { $0.fetchedRanges.append((accountID, folderPath, uids)) }
        return folder.messages.values.filter { uids.contains($0.uid) }.sorted { $0.uid < $1.uid }
    }

    func fetchFlags(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags] {
        let folder = try folder(folderPath)
        server.state.withLock { $0.flagRanges.append((accountID, folderPath, uids)) }
        return folder.messages.filter { uids.contains($0.key) }.mapValues(\.flags)
    }

    func searchUnseen(in folderPath: String) async throws -> [UInt32] {
        let folder = try folder(folderPath)
        server.state.withLock { $0.unseenSearchCount += 1 }
        return folder.messages.values.filter { !$0.flags.contains(.seen) }.map(\.uid).sorted()
    }

    func fetchRawMessage(in folderPath: String, uid: UInt32) async throws -> Data {
        let folder = try folder(folderPath)
        server.state.withLock {
            $0.rawFetchCount += 1
            $0.rawFetches.append((accountID, folderPath, uid))
        }
        guard let raw = folder.raw[uid] else {
            throw IMAPError.commandFailed(command: "UID FETCH", message: "No message with UID \(uid)")
        }
        return raw
    }

    func logout() async {}
}

extension FakeSession: IMAPPreviewSession {
    /// Every existing message's preview is "Preview <uid>".
    func fetchPreviews(in folderPath: String, uidValidity: UInt32, uids: [UInt32]) async throws -> [UInt32: String] {
        let folder = try folder(folderPath)
        let error = server.state.withLock { state -> IMAPError? in
            state.previewRequests.append((folderPath, uids))
            return state.previewError
        }
        if let error { throw error }
        guard folder.uidValidity == uidValidity else { return [:] }
        var previews: [UInt32: String] = [:]
        for uid in uids where folder.messages[uid] != nil { previews[uid] = "Preview \(uid)" }
        return previews
    }
}

extension FakeSession: IMAPSearchSession {
    /// Matches case and diacritic insensitive substrings: TEXT in the subject and addresses,
    /// X-GM-RAW's words (operators skipped) in the subject.
    func searchUIDs(
        in folderPath: String, matching criteria: [IMAPSearchCriterion]
    ) async throws -> (uidValidity: UInt32, uids: [UInt32]) {
        let folder = try folder(folderPath)
        let refused = server.state.withLock { state -> Bool in
            state.searchRequests.append((accountID, folderPath, criteria))
            return state.refusedSearchFolders.contains(folderPath)
        }
        if refused { throw IMAPError.commandFailed(command: "UID SEARCH", message: "refused") }
        func contains(_ haystack: String, _ needle: String) -> Bool {
            haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        func addresses(_ list: [EmailAddress]) -> String {
            list.map { "\($0.name ?? "") \($0.address)" }.joined(separator: " ")
        }
        func matches(_ message: MessageSummary, _ criterion: IMAPSearchCriterion) -> Bool {
            switch criterion {
            case .text(let text):
                contains(message.subject + " " + addresses(message.from + message.to + message.cc), text)
            case .from(let text): contains(addresses(message.from), text)
            case .to(let text): contains(addresses(message.to + message.cc), text)
            case .subject(let text): contains(message.subject, text)
            case .unseen: !message.flags.contains(.seen)
            case .flagged: message.flags.contains(.flagged)
            case .before, .since: true
            case .gmailRaw(let raw):
                raw.split(separator: " ").filter { !$0.contains(":") }.allSatisfy { contains(message.subject, String($0)) }
            }
        }
        let uids = folder.messages.values.filter { message in criteria.allSatisfy { matches(message, $0) } }.map(\.uid)
        return (folder.uidValidity, uids.sorted())
    }
}

/// Fixed `NetworkConditions` for tests.
struct FixedNetwork: NetworkConditions {
    var allowsBackgroundDownloads: Bool
}
