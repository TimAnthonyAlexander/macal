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
    /// Cached messages matching `query` (see `SearchQuery` for the syntax) within its scope,
    /// best match first (bm25 rank, newer first on equal rank), at most `limit`, each message
    /// once even when it is cached in several folders. Emits the current result first, then
    /// again whenever it changes. An empty query emits an empty list.
    func search(_ query: SearchQuery, limit: Int) -> AsyncStream<[MessageSummary]>
    /// Searches the servers for `query`: UID SEARCH in the scope's folders of every account
    /// (X-GM-RAW on Gmail; Gmail's All Mail for `.allMail`). Hits that were not cached are
    /// fetched and cached, so the next local search finds them. Returns the hits that are
    /// cached now, newest first, at most `limit` per folder searched. Read-only: EXAMINE.
    func searchServer(_ query: SearchQuery, limit: Int) async throws -> [MessageSummary]
    /// Cached messages dated `since` or later whose From address is one of `fromAddresses`
    /// (compared lowercased and trimmed), across all accounts, newest first, at most `limit`.
    /// Each message once per account even when it is cached in several folders (the Inbox copy
    /// wins); Trash and Junk are left out. Emits the current result first, then every change.
    func messages(fromAddresses: Set<String>, since: Date, limit: Int) -> AsyncStream<[MessageSummary]>
}

public enum AccountSyncState: Sendable, Hashable {
    case idle(lastSync: Date?)
    case syncing
    case failed(message: String)
    /// Credentials are missing or rejected; the UI should ask for the password or a new sign-in.
    case needsAuthentication
}

/// New mail as the sync finds it, for notifications. `DefaultMailSyncEngine` implements it
/// next to `MailSyncEngine`.
public protocol NewMailSource: Sendable {
    /// Each element is the unread mail that arrived in one inbox in one sync, oldest first.
    /// Mail found by an account's or folder's first sync is never reported. Emits nothing on
    /// subscribing.
    func newMail() -> AsyncStream<[MessageSummary]>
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
