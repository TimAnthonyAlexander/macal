import Foundation

/// What a folder is used for. Taken from SPECIAL-USE (RFC 6154) / Gmail XLIST flags,
/// falling back to well-known names when the server does not mark folders.
public enum FolderRole: String, Codable, Sendable, Hashable, CaseIterable {
    case inbox, sent, drafts, trash, junk, archive, all, flagged, important
    case none
}

public struct MailFolder: Codable, Sendable, Hashable, Identifiable {
    public var accountID: UUID
    /// The raw IMAP mailbox name as the server sends it (modified UTF-7), used for commands.
    public var path: String
    /// Human-readable last path component, decoded from modified UTF-7.
    public var displayName: String
    /// Hierarchy delimiter, e.g. "/" or ".". Nil if the server has a flat namespace.
    public var delimiter: String?
    public var role: FolderRole
    /// False for \Noselect / \NonExistent containers.
    public var isSelectable: Bool

    public var id: String { "\(accountID.uuidString)|\(path)" }

    public init(
        accountID: UUID, path: String, displayName: String, delimiter: String?,
        role: FolderRole, isSelectable: Bool
    ) {
        self.accountID = accountID
        self.path = path
        self.displayName = displayName
        self.delimiter = delimiter
        self.role = role
        self.isSelectable = isSelectable
    }
}

public struct FolderStatus: Codable, Sendable, Hashable {
    public var uidValidity: UInt32
    public var uidNext: UInt32
    public var messageCount: Int
    public var unseenCount: Int

    public init(uidValidity: UInt32, uidNext: UInt32, messageCount: Int, unseenCount: Int) {
        self.uidValidity = uidValidity
        self.uidNext = uidNext
        self.messageCount = messageCount
        self.unseenCount = unseenCount
    }
}

public struct EmailAddress: Codable, Sendable, Hashable {
    public var name: String?
    public var address: String

    public init(name: String?, address: String) {
        self.name = name
        self.address = address
    }
}

public struct MessageFlags: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let seen = MessageFlags(rawValue: 1 << 0)
    public static let answered = MessageFlags(rawValue: 1 << 1)
    public static let flagged = MessageFlags(rawValue: 1 << 2)
    public static let deleted = MessageFlags(rawValue: 1 << 3)
    public static let draft = MessageFlags(rawValue: 1 << 4)
}

/// One message as shown in a message list. Built from ENVELOPE, FLAGS, INTERNALDATE,
/// RFC822.SIZE and BODYSTRUCTURE without downloading the body.
public struct MessageSummary: Codable, Sendable, Hashable, Identifiable {
    public var accountID: UUID
    public var folderPath: String
    public var uidValidity: UInt32
    public var uid: UInt32
    /// The Message-ID header, without angle brackets, if present.
    public var messageID: String?
    public var subject: String
    public var from: [EmailAddress]
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    /// The Date header, falling back to INTERNALDATE.
    public var date: Date
    public var flags: MessageFlags
    public var size: Int
    public var hasAttachments: Bool
    /// The first ~200 characters of the message text, whitespace collapsed, for the list.
    /// Nil until sync has fetched it.
    public var preview: String?

    public var id: String { "\(accountID.uuidString)|\(folderPath)|\(uidValidity)|\(uid)" }

    public init(
        accountID: UUID, folderPath: String, uidValidity: UInt32, uid: UInt32,
        messageID: String?, subject: String, from: [EmailAddress], to: [EmailAddress],
        cc: [EmailAddress], date: Date, flags: MessageFlags, size: Int, hasAttachments: Bool,
        preview: String? = nil
    ) {
        self.preview = preview
        self.accountID = accountID
        self.folderPath = folderPath
        self.uidValidity = uidValidity
        self.uid = uid
        self.messageID = messageID
        self.subject = subject
        self.from = from
        self.to = to
        self.cc = cc
        self.date = date
        self.flags = flags
        self.size = size
        self.hasAttachments = hasAttachments
    }
}

public struct AttachmentInfo: Codable, Sendable, Hashable {
    public var filename: String?
    public var mimeType: String
    public var size: Int
    /// Content-ID without angle brackets, for inline images referenced as cid: in HTML.
    public var contentID: String?
    public var isInline: Bool

    public init(filename: String?, mimeType: String, size: Int, contentID: String?, isInline: Bool) {
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.contentID = contentID
        self.isInline = isInline
    }
}

/// A fully parsed message body, produced by `MIMEParser` from the raw RFC 5322 bytes.
public struct MessageContent: Codable, Sendable, Hashable {
    public var plainText: String?
    public var html: String?
    public var attachments: [AttachmentInfo]

    public init(plainText: String?, html: String?, attachments: [AttachmentInfo]) {
        self.plainText = plainText
        self.html = html
        self.attachments = attachments
    }
}
