import Foundation
import MacalCore
import UniformTypeIdentifiers

/// Drafts for replying to and forwarding a parsed message.
///
/// `sender` is the identity the draft is sent from. `ownAddresses` lists the user's other
/// addresses (aliases, other accounts); together with `sender` they are never put on a
/// reply-all and mark a message as the user's own.
public enum ReplyBuilder {
    public static func reply(
        to original: ParsedMessage, from sender: EmailAddress, ownAddresses: [EmailAddress] = [],
        timeZone: TimeZone = .current
    ) -> OutgoingMessage {
        let own = ownSet(sender, ownAddresses)
        let to: [EmailAddress]
        if !original.replyTo.isEmpty {
            to = original.replyTo
        } else if isOwn(original, own) {
            // Replying to a message the user sent goes to its recipients again.
            to = original.to
        } else {
            to = original.from
        }
        return draft(original, sender: sender, to: dedupe(to), cc: [], timeZone: timeZone)
    }

    public static func replyAll(
        to original: ParsedMessage, from sender: EmailAddress, ownAddresses: [EmailAddress] = [],
        timeZone: TimeZone = .current
    ) -> OutgoingMessage {
        let own = ownSet(sender, ownAddresses)
        let primary: [EmailAddress]
        if !original.replyTo.isEmpty {
            primary = original.replyTo
        } else if isOwn(original, own) {
            primary = []
        } else {
            primary = original.from
        }
        var to = dedupe(primary + original.to, excluding: own)
        var cc = dedupe(original.cc, excluding: own.union(to.map { key($0) }))
        if to.isEmpty {
            to = cc
            cc = []
        }
        return draft(original, sender: sender, to: to, cc: cc, timeZone: timeZone)
    }

    /// A forward with the original's text below a "Begin forwarded message:" block and
    /// every attachment of the original. `raw` is the original's RFC 5322 bytes.
    public static func forward(
        _ original: ParsedMessage, raw: Data, from sender: EmailAddress, timeZone: TimeZone = .current
    ) throws -> OutgoingMessage {
        var attachments: [OutgoingAttachment] = []
        for (index, info) in original.content.attachments.enumerated() {
            let data = try MIMEParser.attachmentData(raw, index: index)
            attachments.append(OutgoingAttachment(
                filename: info.filename ?? defaultFilename(index: index, mimeType: info.mimeType),
                mimeType: info.mimeType,
                data: data
            ))
        }

        var header = ["Begin forwarded message:", ""]
        if !original.from.isEmpty { header.append("From: " + display(original.from)) }
        header.append("Subject: " + (original.subject ?? ""))
        if let date = original.date { header.append("Date: " + displayDate(date, timeZone: timeZone)) }
        if !original.to.isEmpty { header.append("To: " + display(original.to)) }

        let quoted = QuotedOriginal(
            attribution: header.joined(separator: "\n"),
            text: originalText(original),
            html: originalHTML(original),
            isForward: true
        )
        return OutgoingMessage(
            from: sender, to: [],
            subject: "Fwd: " + stripPrefixes(original.subject ?? "", kinds: forwardPrefixes),
            body: "",
            quoted: quoted,
            attachments: attachments,
            inReplyTo: original.messageID,
            references: []
        )
    }

    // MARK: - Subject

    static let replyPrefixes: Set<String> = ["re", "aw"]
    static let forwardPrefixes: Set<String> = ["fwd", "fw", "wg"]

    public static func replySubject(_ subject: String) -> String {
        "Re: " + stripPrefixes(subject, kinds: replyPrefixes)
    }

    public static func forwardSubject(_ subject: String) -> String {
        "Fwd: " + stripPrefixes(subject, kinds: forwardPrefixes)
    }

    /// Removes leading prefixes of the given kinds ("Re:", "AW:", "Re[2]:", "RE :"), any number of them.
    static func stripPrefixes(_ subject: String, kinds: Set<String>) -> String {
        var rest = Substring(subject.trimmingCharacters(in: .whitespaces))
        while let match = rest.prefixMatch(of: #/(?i)([a-z]{2,3})\s*(?:\[\d+\]|\(\d+\))?\s*:\s*/#),
              kinds.contains(match.output.1.lowercased()) {
            rest = rest[match.range.upperBound...]
        }
        return String(rest)
    }

    // MARK: - Body

    private static func draft(
        _ original: ParsedMessage, sender: EmailAddress, to: [EmailAddress], cc: [EmailAddress], timeZone: TimeZone
    ) -> OutgoingMessage {
        var references = original.references
        if references.isEmpty, original.inReplyTo.count == 1 {
            references = original.inReplyTo
        }
        if let id = original.messageID, !references.contains(id) {
            references.append(id)
        }

        let name = original.from.first.map { $0.name ?? $0.address } ?? "Unknown sender"
        let attribution = original.date.map { "On \(displayDate($0, timeZone: timeZone)), \(name) wrote:" } ?? "\(name) wrote:"
        let quoted = QuotedOriginal(
            attribution: attribution, text: originalText(original), html: originalHTML(original), isForward: false
        )
        return OutgoingMessage(
            from: sender, to: to, cc: cc,
            subject: replySubject(original.subject ?? ""),
            body: "",
            quoted: quoted,
            inReplyTo: original.messageID,
            references: references
        )
    }

    /// The original's plain text, or text derived from its HTML, without trailing blank lines.
    static func originalText(_ original: ParsedMessage) -> String {
        let text: String
        if let plain = original.content.plainText, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = plain
        } else if let html = original.content.html {
            text = HTMLText.plainText(html)
        } else {
            text = original.content.plainText ?? ""
        }
        var lines = BodyEncoder.normalizeLineEndings(text).split(separator: "\n", omittingEmptySubsequences: false)
        while let last = lines.last, last.allSatisfy({ $0 == " " || $0 == "\t" }) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// The original's HTML body, unsanitized (the builder sanitizes when it sends), or nil
    /// when it has none or it is blank.
    static func originalHTML(_ original: ParsedMessage) -> String? {
        guard let html = original.content.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return html
    }

    static func quote(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            if line.isEmpty { return ">" }
            return line.hasPrefix(">") ? ">" + line : "> " + line
        }.joined(separator: "\n")
    }

    static func displayDate(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d, yyyy 'at' h:mm a"
        return formatter.string(from: date)
    }

    private static func display(_ addresses: [EmailAddress]) -> String {
        addresses.map { address in
            guard let name = address.name, !name.isEmpty else { return address.address }
            return "\(name) <\(address.address)>"
        }.joined(separator: ", ")
    }

    private static func defaultFilename(index: Int, mimeType: String) -> String {
        let base = "Attachment \(index + 1)"
        guard let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension else { return base }
        return base + "." + ext
    }

    // MARK: - Addresses

    private static func key(_ address: EmailAddress) -> String {
        address.address.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func ownSet(_ sender: EmailAddress, _ others: [EmailAddress]) -> Set<String> {
        Set(([sender] + others).map(key))
    }

    private static func isOwn(_ original: ParsedMessage, _ own: Set<String>) -> Bool {
        !original.from.isEmpty && original.from.allSatisfy { own.contains(key($0)) }
    }

    private static func dedupe(_ addresses: [EmailAddress], excluding excluded: Set<String> = []) -> [EmailAddress] {
        var seen = excluded
        return addresses.filter { !key($0).isEmpty && seen.insert(key($0)).inserted }
    }
}
