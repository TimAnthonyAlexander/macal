import Dispatch
import Foundation
import GRDB
import MacalCore
import MacalMIME

public enum MailLibraryError: Error, Sendable, Hashable, LocalizedError {
    /// The message's account is not in the account repository anymore.
    case accountNotFound(UUID)
    /// The message is no longer in the cache, or its folder's UIDVALIDITY changed.
    case messageUnavailable

    public var errorDescription: String? {
        switch self {
        case .accountNotFound: "The account of this message no longer exists."
        case .messageUnavailable: "This message is no longer available. It may have been moved or deleted."
        }
    }
}

/// `MailLibrary` on the local `MailStore`. Streams are GRDB `ValueObservation`s: they emit
/// the current value first, then every change, and stop observing when the stream ends.
public final class GRDBMailLibrary: MailLibrary {
    /// Internal for the offered-times lookup (`GRDBMailLibrary+Offers.swift`).
    let store: MailStore
    let accounts: any AccountRepository
    private let sessionPool: MailSessionPool
    private let observationQueue = DispatchQueue(label: "de.timanthonyalexander.Macal.library-observation")

    /// - Parameter sessionPool: The pool of the sync engine (`DefaultMailSyncEngine.sessionPool`),
    ///   so body downloads reuse the account's IMAP session.
    public init(store: MailStore, accounts: any AccountRepository, sessionPool: MailSessionPool) {
        self.store = store
        self.accounts = accounts
        self.sessionPool = sessionPool
    }

    // MARK: - Streams

    public func folders(accountID: UUID) -> AsyncStream<[MailFolder]> {
        observe { db in try MailStore.fetchFolders(db, accountID: accountID) }
    }

    public func unseenCounts() -> AsyncStream<[String: Int]> {
        observe { db in try MailStore.fetchUnseenCounts(db) }
    }

    public func messages(folderID: String, limit: Int) -> AsyncStream<[MessageSummary]> {
        guard let (accountID, path) = Self.parseFolderID(folderID) else {
            return AsyncStream { continuation in
                continuation.yield([])
                continuation.finish()
            }
        }
        return observe { db in try MailStore.fetchMessages(db, accountID: accountID, path: path, limit: limit) }
    }

    public func messages(role: FolderRole, limit: Int) -> AsyncStream<[MessageSummary]> {
        observe { db in try MailStore.fetchMessages(db, role: role, limit: limit) }
    }

    private func observe<Value: Equatable & Sendable>(
        _ fetch: @escaping @Sendable (Database) throws -> Value
    ) -> AsyncStream<Value> {
        let reader = store.dbPool
        let queue = observationQueue
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let cancellable = ValueObservation.tracking(fetch)
                .removeDuplicates()
                .start(
                    in: reader,
                    scheduling: .async(onQueue: queue),
                    onError: { _ in continuation.finish() },
                    onChange: { continuation.yield($0) }
                )
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }

    // MARK: - Bodies

    /// Also stores the message's preview from the parsed content if its row has none yet.
    public func content(of message: MessageSummary) async throws -> MessageContent {
        let raw = try await rawMessage(for: message)
        let content = try await Self.parse(raw)
        if message.preview?.isEmpty ?? true {
            try? await store.storePreview(await Self.preview(of: content), for: message)
        }
        return content
    }

    @concurrent private static func preview(of content: MessageContent) async -> String {
        MessagePreview.preview(of: content)
    }

    public func attachmentData(of message: MessageSummary, index: Int) async throws -> Data {
        let raw = try await rawMessage(for: message)
        return try await Self.attachment(raw, index: index)
    }

    /// Cached raw bytes, or a BODY.PEEK download through the shared session, then cached.
    func rawMessage(for message: MessageSummary) async throws -> Data {
        if let cached = try await store.rawBody(for: message) { return cached }

        let folder = try await store.folder(accountID: message.accountID, path: message.folderPath)
        guard let folder, folder.uidValidity == message.uidValidity else {
            throw MailLibraryError.messageUnavailable
        }
        guard let account = try accounts.allAccounts().first(where: { $0.id == message.accountID }) else {
            throw MailLibraryError.accountNotFound(message.accountID)
        }
        let path = message.folderPath
        let uid = message.uid
        let raw = try await sessionPool.withSession(account) { session in
            try await session.fetchRawMessage(in: path, uid: uid)
        }
        // A failed cache write must not keep the user from reading the message.
        try? await store.storeRawBody(raw, for: message)
        return raw
    }

    @concurrent private static func parse(_ raw: Data) async throws -> MessageContent {
        try MIMEParser.parse(raw).content
    }

    @concurrent private static func attachment(_ raw: Data, index: Int) async throws -> Data {
        try MIMEParser.attachmentData(raw, index: index)
    }

    // MARK: - Address suggestions

    /// From the store's `messageAddress` table (see `MailStore.fetchAddressSuggestions`). The
    /// addresses of the user's accounts are ranked after all others.
    public func addressSuggestions(matching query: String, limit: Int) async -> [EmailAddress] {
        let own = Set(((try? accounts.allAccounts()) ?? []).map {
            $0.emailAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        return (try? await store.dbPool.read { db in
            try MailStore.fetchAddressSuggestions(db, matching: query, limit: limit, lastAddresses: own)
        }) ?? []
    }

    // MARK: - Search

    /// The calendar `before:` and `after:` days are read in.
    let searchCalendar = Calendar.autoupdatingCurrent

    /// From the store's `messageSearch` index (see `MailStore+Search.swift`).
    public func search(_ query: SearchQuery, limit: Int) -> AsyncStream<[MessageSummary]> {
        let parsed = query.parsed
        let scope = query.scope
        let calendar = searchCalendar
        guard !parsed.isEmpty else {
            return AsyncStream { continuation in continuation.yield([]) }
        }
        return observe { db in
            try MailStore.fetchSearch(db, query: parsed, scope: scope, limit: limit, calendar: calendar)
        }
    }

    public func searchServer(_ query: SearchQuery, limit: Int) async throws -> [MessageSummary] {
        try await ServerSearcher(store: store, sessions: sessionPool, accounts: accounts).search(query, limit: limit)
    }

    // MARK: - Messages from people

    /// From the store's `messageAddress` table (see `MailStore.fetchMessages(_:fromAddresses:since:limit:)`).
    public func messages(fromAddresses: Set<String>, since: Date, limit: Int) -> AsyncStream<[MessageSummary]> {
        let keys = Set(fromAddresses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        guard !keys.isEmpty, limit > 0 else {
            return AsyncStream { continuation in continuation.yield([]) }
        }
        return observe { db in try MailStore.fetchMessages(db, fromAddresses: keys, since: since, limit: limit) }
    }

    // MARK: - Helpers

    /// Splits `MailFolder.id` ("<account UUID>|<path>") at the first "|"; the path may contain "|".
    static func parseFolderID(_ folderID: String) -> (UUID, String)? {
        guard let separator = folderID.firstIndex(of: "|"),
              let accountID = UUID(uuidString: String(folderID[..<separator]))
        else { return nil }
        return (accountID, String(folderID[folderID.index(after: separator)...]))
    }
}
