import Foundation

// Seam between the UI and the mail engine for changing mail and sending it.
// Implemented in MacalLibrary; the UI only talks to these.

public enum MessageAction: Sendable, Hashable {
    case markRead
    case markUnread
    case flag
    case unflag
    /// Moves to the account's Archive folder (Gmail: removes from Inbox, i.e. moves to All Mail).
    case archive
    /// Moves to the account's Trash. Messages already in Trash are deleted permanently.
    case moveToTrash
    case moveToJunk
    case moveToInbox
    /// Moves to a folder of the same account, by `MailFolder.path`.
    case move(toFolderPath: String)
}

/// Changes mail on the server. Updates the local store first (optimistically) so the UI
/// reacts instantly, then the server; on failure the local change is rolled back and the
/// error is thrown.
public protocol MailActions: Sendable {
    /// Applies an action to messages, which may belong to different accounts and folders.
    func perform(_ action: MessageAction, on messages: [MessageSummary]) async throws
    /// Whether `action` makes sense for a message (e.g. no Archive folder → false).
    func canPerform(_ action: MessageAction, on message: MessageSummary) -> Bool
}

/// Sends composed mail.
public protocol MailOutbox: Sendable {
    /// Builds the RFC 5322 message, sends it with the account's transport
    /// (SMTP; for Microsoft accounts Microsoft Graph when SMTP is refused), and files a copy
    /// in the account's Sent folder unless the provider already does (Gmail, Graph).
    func send(_ message: OutgoingMessage, from accountID: UUID) async throws
    /// A reply, reply-all or forward draft for a cached message, with headers set, `quoted`
    /// filled in, `from` set to the account's `fromAddress`, and `body` holding only the
    /// account's signature (if any) for the user to write above.
    func draft(_ kind: DraftKind, of message: MessageSummary) async throws -> OutgoingMessage
    /// Saves the message to the account's Drafts folder (APPEND with \Draft and \Seen) and
    /// removes the previous version if `replacing` is given. Returns the handle for the next
    /// save or delete.
    func saveDraft(_ message: OutgoingMessage, from accountID: UUID, replacing previous: DraftHandle?) async throws -> DraftHandle
    /// Removes a saved draft (after sending, or when the user discards it).
    func deleteDraft(_ handle: DraftHandle) async throws
}

/// The send transport the outbox learned per account: Microsoft accounts whose SMTP sign-in
/// was refused send through Microsoft Graph from then on. Read and set by account export and
/// import so a moved account keeps it.
public protocol MailSendTransportSettings: Sendable {
    func sendsThroughMicrosoftGraph(accountID: UUID) async -> Bool
    /// Records that the account sends through Microsoft Graph.
    func setSendsThroughMicrosoftGraph(accountID: UUID) async throws
}

/// Where a saved draft lives on the server.
public struct DraftHandle: Sendable, Hashable, Codable {
    public var accountID: UUID
    public var folderPath: String
    /// From APPENDUID; nil when the server has no UIDPLUS (then found by Message-ID).
    public var uid: UInt32?
    public var uidValidity: UInt32?
    /// The draft's Message-ID, without angle brackets.
    public var messageID: String

    public init(accountID: UUID, folderPath: String, uid: UInt32?, uidValidity: UInt32?, messageID: String) {
        self.accountID = accountID
        self.folderPath = folderPath
        self.uid = uid
        self.uidValidity = uidValidity
        self.messageID = messageID
    }
}

public enum DraftKind: Sendable, Hashable {
    case reply, replyAll, forward
}
