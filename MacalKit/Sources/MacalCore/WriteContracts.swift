import Foundation

// Server-changing IMAP operations, kept separate from the read-only `IMAPSession`
// so read paths can never change server state by accident.

public enum FlagChange: Sendable, Hashable {
    case add(MessageFlags)
    case remove(MessageFlags)
}

public protocol IMAPWriteSession: IMAPSession {
    /// UID STORE +FLAGS.SILENT / -FLAGS.SILENT for the given UIDs.
    func store(_ change: FlagChange, uids: [UInt32], in folderPath: String) async throws
    /// UID MOVE when the server supports MOVE (RFC 6851); otherwise UID COPY, then
    /// \Deleted and UID EXPUNGE (RFC 4315) limited to exactly these UIDs.
    /// Never sends a plain EXPUNGE that could remove other messages.
    func move(uids: [UInt32], from folderPath: String, to destinationPath: String) async throws
    /// Marks \Deleted and UID EXPUNGEs exactly these UIDs. Used only for Trash/Junk emptying
    /// and deleting from Trash; moving to Trash uses `move`.
    func expunge(uids: [UInt32], in folderPath: String) async throws
    /// APPEND a raw message (e.g. a sent message or a draft) with flags.
    /// Returns the new UID when the server reports APPENDUID (UIDPLUS).
    @discardableResult
    func append(_ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?) async throws -> UInt32?
    func createFolder(_ path: String) async throws
    func deleteFolder(_ path: String) async throws
    /// Waits for server-side changes in a folder with IDLE (RFC 2177) and returns when
    /// the server reports EXISTS/EXPUNGE/FETCH or after `timeout`. Returns true if something changed.
    func idle(in folderPath: String, timeout: Duration) async throws -> Bool
}

public protocol IMAPWriteSessionFactory: Sendable {
    func connectForWriting(account: MailAccount, credential: Credential) async throws -> any IMAPWriteSession
}

/// A message being composed, turned into RFC 5322 bytes by `MessageBuilder` (MacalMIME).
public struct OutgoingMessage: Sendable, Hashable {
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    /// The text the user wrote (including the signature), as plain text. Always sent as the
    /// text/plain part. When `quoted` is set, this is only the user's own text: the builder
    /// appends the quote.
    public var body: String
    /// The same text with formatting, as an HTML fragment (no <html>/<body>). When set it is
    /// the text/html part; when nil the builder derives a minimal HTML version from `body`.
    public var htmlBody: String?
    /// The original message of a reply or forward. The builder appends it to both parts:
    /// as "> " lines to the plain text and as a styled <blockquote> to the HTML.
    public var quoted: QuotedOriginal?
    public var attachments: [OutgoingAttachment]
    /// For replies and forwards: Message-ID of the original, without angle brackets.
    public var inReplyTo: String?
    /// For replies: the original's References plus its Message-ID, oldest first.
    public var references: [String]
    /// An iMIP (RFC 6047) calendar object, sent as a third alternative next to the text and
    /// HTML parts, e.g. the METHOD:REPLY that answers an invitation.
    public var calendar: OutgoingCalendarPart?

    public init(
        from: EmailAddress, to: [EmailAddress], cc: [EmailAddress] = [], bcc: [EmailAddress] = [],
        subject: String, body: String, htmlBody: String? = nil, quoted: QuotedOriginal? = nil,
        attachments: [OutgoingAttachment] = [], inReplyTo: String? = nil, references: [String] = [],
        calendar: OutgoingCalendarPart? = nil
    ) {
        self.calendar = calendar
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.htmlBody = htmlBody
        self.quoted = quoted
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

/// The original message quoted in a reply or included in a forward.
public struct QuotedOriginal: Sendable, Hashable {
    /// "On Dec 9, 2026 at 3:00 PM, Name wrote:" for replies; for forwards the
    /// "Begin forwarded message:" block with From/Subject/Date/To lines.
    public var attribution: String
    /// The original's text (plain, or derived from its HTML), unquoted.
    public var text: String
    /// The original's HTML body if it had one, for a faithful HTML quote. Sanitized by the
    /// builder (scripts, event handlers and remote-loading tags removed) before sending.
    public var html: String?
    public var isForward: Bool

    public init(attribution: String, text: String, html: String?, isForward: Bool) {
        self.attribution = attribution
        self.text = text
        self.html = html
        self.isForward = isForward
    }
}

/// A text/calendar body part: `Content-Type: text/calendar; charset=utf-8; method=<method>`.
public struct OutgoingCalendarPart: Sendable, Hashable {
    /// The iTIP method, e.g. "REPLY". Must match the METHOD inside `text`.
    public var method: String
    /// The VCALENDAR object, folded, with CRLF line endings.
    public var text: String

    public init(method: String, text: String) {
        self.method = method
        self.text = text
    }
}

public struct OutgoingAttachment: Sendable, Hashable {
    public var filename: String
    public var mimeType: String
    public var data: Data

    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }
}
