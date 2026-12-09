import Foundation
import MacalCore

/// A message parsed from raw RFC 5322 bytes.
public struct ParsedMessage: Sendable, Hashable {
    /// Top-level header fields, in order.
    public var headers: MessageHeaders
    /// Decoded Subject, nil when the header is missing.
    public var subject: String?
    public var from: [EmailAddress]
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var replyTo: [EmailAddress]
    /// The Date header; nil when missing or unparseable.
    public var date: Date?
    /// Message-ID without angle brackets.
    public var messageID: String?
    /// Message IDs from In-Reply-To, without angle brackets. Usually one.
    public var inReplyTo: [String]
    /// Message IDs from References, without angle brackets, oldest first.
    public var references: [String]
    public var content: MessageContent

    public init(
        headers: MessageHeaders, subject: String?, from: [EmailAddress], to: [EmailAddress],
        cc: [EmailAddress], bcc: [EmailAddress], replyTo: [EmailAddress], date: Date?,
        messageID: String?, inReplyTo: [String], references: [String], content: MessageContent
    ) {
        self.headers = headers
        self.subject = subject
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.date = date
        self.messageID = messageID
        self.inReplyTo = inReplyTo
        self.references = references
        self.content = content
    }

    init(headers: MessageHeaders, content: MessageContent) {
        func addresses(_ name: String) -> [EmailAddress] {
            headers.rawValues(name).flatMap(AddressListParser.parse)
        }
        self.init(
            headers: headers,
            subject: headers["subject"],
            from: addresses("from"),
            to: addresses("to"),
            cc: addresses("cc"),
            bcc: addresses("bcc"),
            replyTo: addresses("reply-to"),
            date: headers.rawValue("date").flatMap(MailDateParser.parse),
            messageID: headers.rawValue("message-id").flatMap { MessageIDs.parse($0).first },
            inReplyTo: headers.rawValues("in-reply-to").flatMap(MessageIDs.parse),
            references: headers.rawValues("references").flatMap(MessageIDs.parse),
            content: content
        )
    }
}

enum MessageIDs {
    /// IDs in angle brackets; when there are none, whitespace-separated tokens (broken clients).
    static func parse(_ value: String) -> [String] {
        var ids: [String] = []
        var current: String?
        for character in value {
            if character == "<" {
                current = ""
            } else if character == ">" {
                if let id = current?.trimmingCharacters(in: .whitespaces), !id.isEmpty { ids.append(id) }
                current = nil
            } else if current != nil {
                current?.append(character)
            }
        }
        if !ids.isEmpty { return ids }
        return value.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }).map(String.init)
    }
}
