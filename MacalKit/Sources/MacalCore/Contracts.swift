import Foundation

// The seams between MacalKit's parts. Each wave-1 workstream implements one of these;
// the store, sync engine and UI depend only on these signatures. Change a signature only
// together with every implementation and caller.

/// Secrets for accounts, backed by the Keychain (`KeychainCredentialStore`).
public protocol CredentialStore: Sendable {
    func credential(for accountID: UUID) throws -> Credential?
    func save(_ credential: Credential, for accountID: UUID) throws
    func delete(for accountID: UUID) throws
}

/// Hands out a currently valid credential, refreshing OAuth tokens when they expire
/// and persisting refreshed tokens through the `CredentialStore`.
public protocol CredentialProvider: Sendable {
    func validCredential(for account: MailAccount) async throws -> Credential
}

/// One authenticated IMAP connection. Implemented on swift-nio-imap (`IMAPConnection`).
/// All folder access uses EXAMINE unless a method says otherwise.
public protocol IMAPSession: Sendable {
    func listFolders() async throws -> [MailFolder]
    func status(of folderPath: String) async throws -> FolderStatus
    /// Summaries for every message whose UID is in `uids` (inclusive), ascending by UID.
    func fetchSummaries(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [MessageSummary]
    /// The flags of every message whose UID is in `uids` (inclusive), from UID FETCH FLAGS only.
    /// The keys are exactly the UIDs in `uids` that still exist. A range past UIDNEXT yields an
    /// empty result, not an error.
    func fetchFlags(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags]
    /// The UIDs of every message in the folder without \Seen (UID SEARCH UNSEEN after EXAMINE),
    /// ascending.
    func searchUnseen(in folderPath: String) async throws -> [UInt32]
    /// The full raw message (BODY.PEEK[]), so reading never sets \Seen implicitly.
    func fetchRawMessage(in folderPath: String, uid: UInt32) async throws -> Data
    func logout() async
}

public protocol IMAPSessionFactory: Sendable {
    func connect(account: MailAccount, credential: Credential) async throws -> any IMAPSession
}

/// Sends a fully formed RFC 5322 message. Implemented on swift-nio + NIOSSL (`SMTPClient`).
public protocol MailSender: Sendable {
    /// Connects, authenticates and quits without sending. For account setup checks.
    func verify(account: MailAccount, credential: Credential) async throws
    func send(rawMessage: Data, from: String, recipients: [String], account: MailAccount, credential: Credential) async throws
}

/// Persists the list of accounts (not their secrets).
public protocol AccountRepository: Sendable {
    func allAccounts() throws -> [MailAccount]
    func save(_ account: MailAccount) throws
    func delete(id: UUID) throws
}

/// An IMAP/SMTP account found in macOS Internet Accounts, ready to become a `MailAccount`
/// once the user enters its password.
public struct ImportCandidate: Sendable, Hashable, Identifiable {
    public var internetAccountsIdentifier: String
    public var displayName: String
    public var emailAddress: String
    public var username: String
    /// `.password` for IMAP and Google (app password); `.microsoftOAuth` for Exchange/Outlook.
    public var auth: AuthMethod
    public var imap: ServerEndpoint
    public var smtp: ServerEndpoint?
    /// Set when this IMAP account is already imported.
    public var alreadyImported: Bool

    public var id: String { internetAccountsIdentifier }

    public init(
        internetAccountsIdentifier: String, displayName: String, emailAddress: String,
        username: String, auth: AuthMethod, imap: ServerEndpoint, smtp: ServerEndpoint?,
        alreadyImported: Bool
    ) {
        self.internetAccountsIdentifier = internetAccountsIdentifier
        self.displayName = displayName
        self.emailAddress = emailAddress
        self.username = username
        self.auth = auth
        self.imap = imap
        self.smtp = smtp
        self.alreadyImported = alreadyImported
    }
}
