import Foundation

// The seam between the mail engine (MacalLibrary: local store + sync) and the UI.
// The UI reads everything from the local store through `MailLibrary` and asks
// `MailSyncEngine` to fetch from servers. It never talks to IMAP directly.

/// Read side: everything the UI shows comes from the local cache, so the app opens
/// instantly and works offline. Streams emit the current value first, then every change.
public protocol MailLibrary: Sendable {
    /// Cached folders of one account, in display order (Inbox first, then roles, then the rest).
    func folders(accountID: UUID) -> AsyncStream<[MailFolder]>
    /// Unseen counts keyed by `MailFolder.id`, for every cached folder of every account.
    func unseenCounts() -> AsyncStream<[String: Int]>
    /// The newest `limit` cached messages of a folder (by `MailFolder.id`), newest first.
    func messages(folderID: String, limit: Int) -> AsyncStream<[MessageSummary]>
    /// The newest `limit` cached messages of a role (e.g. `.inbox`) across all accounts, newest first.
    func messages(role: FolderRole, limit: Int) -> AsyncStream<[MessageSummary]>
    /// Parsed body. Served from cache when the raw message was downloaded before;
    /// otherwise downloads it (BODY.PEEK), caches the raw bytes, then parses.
    func content(of message: MessageSummary) async throws -> MessageContent
    /// Decoded bytes of `content(of:).attachments[index]`.
    func attachmentData(of message: MessageSummary, index: Int) async throws -> Data
    /// Addresses seen in cached mail (From, To, Cc) whose name or address contains `query`
    /// (case-insensitive), most frequently and recently used first, deduplicated by address.
    /// For recipient autocomplete; the app merges these with Contacts.
    func addressSuggestions(matching query: String, limit: Int) async -> [EmailAddress]
}

public enum AccountSyncState: Sendable, Hashable {
    case idle(lastSync: Date?)
    case syncing
    case failed(message: String)
    /// Credentials are missing or rejected; the UI should ask for the password or a new sign-in.
    case needsAuthentication
}

/// Write side: pulls server state into the local store.
public protocol MailSyncEngine: Sendable {
    /// Starts periodic background sync of all accounts from the `AccountRepository`.
    func start() async
    func stop() async
    /// Re-reads the account list (after an account was added, edited or removed),
    /// drops cached data of removed accounts, and syncs new ones.
    func accountsChanged() async
    /// Syncs folder lists and recent messages now. Nil means all accounts.
    func syncNow(accountID: UUID?) async
    /// Fetches the next page of older messages for a folder (scrolling past the cached range).
    func loadOlder(folderID: String) async
    /// Sync state per account ID. Emits the current value first.
    func states() -> AsyncStream<[UUID: AccountSyncState]>
}
