import Foundation
import MacalCore
import UniformTypeIdentifiers

public enum MessageBuilderError: Error, Sendable, Equatable {
    /// An address that cannot be written as a mailbox (no "@", line breaks, bad domain).
    case invalidAddress(String)
}

/// A message ready for SMTP and for APPEND to Sent/Drafts.
public struct BuiltMessage: Sendable, Hashable {
    /// RFC 5322 bytes with CRLF line endings. Bcc is not included unless built `includingBcc`.
    public var raw: Data
    /// The Message-ID header, without angle brackets.
    public var messageID: String
    /// MAIL FROM address.
    public var envelopeFrom: String
    /// RCPT TO addresses: To, Cc and Bcc, deduplicated (case-insensitive), in that order.
    public var recipients: [String]

    public init(raw: Data, messageID: String, envelopeFrom: String, recipients: [String]) {
        self.raw = raw
        self.messageID = messageID
        self.envelopeFrom = envelopeFrom
        self.recipients = recipients
    }
}

/// Turns an `OutgoingMessage` into RFC 5322 / MIME bytes.
///
/// The body is multipart/alternative (text/plain, and text/html from `htmlBody` or derived
/// from `body`; both followed by the `quoted` original when set); with
/// attachments that part is wrapped in multipart/mixed with each attachment in base64.
public enum MessageBuilder {
    /// - Parameter includingBcc: Writes a Bcc header too. Only for drafts saved to the
    ///   Drafts folder, so Bcc survives reopening; never for a message that is sent.
    public static func build(
        _ message: OutgoingMessage, date: Date = .now, messageIDDomain: String, includingBcc: Bool = false
    ) throws -> BuiltMessage {
        try build(message, date: date, messageIDDomain: messageIDDomain, timeZone: .current, includingBcc: includingBcc)
    }

    static func build(
        _ message: OutgoingMessage, date: Date, messageIDDomain: String, timeZone: TimeZone, includingBcc: Bool = false
    ) throws -> BuiltMessage {
        let messageID = UUID().uuidString + "@" + idDomain(messageIDDomain, from: message.from.address)

        var headers: [String] = []
        headers.append("Date: " + rfc5322Date(date, timeZone: timeZone))
        headers.append(try AddressFormatter.field("From", [message.from]))
        if !message.to.isEmpty { headers.append(try AddressFormatter.field("To", message.to)) }
        if !message.cc.isEmpty { headers.append(try AddressFormatter.field("Cc", message.cc)) }
        // Bcc addresses are validated so a bad one fails here rather than at RCPT TO.
        for address in message.bcc { _ = try AddressFormatter.addrSpec(address.address) }
        if includingBcc, !message.bcc.isEmpty { headers.append(try AddressFormatter.field("Bcc", message.bcc)) }

        var subject = HeaderFolder("Subject")
        HeaderText.appendUnstructured(message.subject, to: &subject)
        headers.append(subject.text)
        headers.append("Message-ID: <\(messageID)>")

        if let inReplyTo = message.inReplyTo.flatMap(cleanID) {
            var folder = HeaderFolder("In-Reply-To")
            folder.append("<\(inReplyTo)>")
            headers.append(folder.text)
        }
        let references = message.references.compactMap(cleanID)
        if !references.isEmpty {
            var folder = HeaderFolder("References")
            for id in references { folder.append("<\(id)>") }
            headers.append(folder.text)
        }
        headers.append("MIME-Version: 1.0")
        headers.append("User-Agent: Macal")

        var root = alternativePart(plain: plainText(message), html: htmlDocument(message), calendar: message.calendar)
        if !message.attachments.isEmpty {
            root = MIMEPart.multipart("mixed", [root] + message.attachments.map(attachmentPart))
        }
        let rendered = root.render()

        var raw = Data((headers + rendered.headers).joined(separator: "\r\n").utf8)
        raw.append(contentsOf: Array("\r\n\r\n".utf8))
        raw.append(rendered.body)

        var seen = Set<String>()
        var recipients: [String] = []
        for address in message.to + message.cc + message.bcc {
            let value = address.address.trimmingCharacters(in: .whitespaces)
            if seen.insert(value.lowercased()).inserted { recipients.append(value) }
        }

        return BuiltMessage(
            raw: raw,
            messageID: messageID,
            envelopeFrom: message.from.address.trimmingCharacters(in: .whitespaces),
            recipients: recipients
        )
    }

    // MARK: - Bodies

    static let quoteStyle = "margin:0 0 0 .8ex;border-left:2px solid #c8c8c8;padding-left:1ex"

    /// The text/plain part: `body`, then for a reply a blank line, the attribution and the
    /// original as "> " lines; for a forward the attribution block, a blank line and the
    /// original unprefixed. LF line endings.
    static func plainText(_ message: OutgoingMessage) -> String {
        let body = BodyEncoder.normalizeLineEndings(message.body)
        guard let quoted = message.quoted else { return body }
        let attribution = BodyEncoder.normalizeLineEndings(quoted.attribution)
        let original = trimmingTrailingBlankLines(BodyEncoder.normalizeLineEndings(quoted.text))
        var head = body
        while head.hasSuffix("\n") { head.removeLast() }
        let prefix = head.isEmpty ? "" : head + "\n\n"
        if quoted.isForward {
            return prefix + attribution + "\n\n" + original + (original.isEmpty ? "" : "\n")
        }
        return prefix + attribution + "\n" + ReplyBuilder.quote(original) + "\n"
    }

    /// The text/html part: `htmlBody` (or HTML derived from `body`) and the quote, in a
    /// minimal document with the system font. Without either, exactly the derived document.
    static func htmlDocument(_ message: OutgoingMessage) -> String {
        let body = BodyEncoder.normalizeLineEndings(message.body)
        guard message.htmlBody != nil || message.quoted != nil else { return PlainTextHTML.document(body) }
        var fragment = message.htmlBody.map(BodyEncoder.normalizeLineEndings) ?? PlainTextHTML.fragment(body)
        if let quoted = message.quoted {
            if !fragment.isEmpty, !fragment.hasSuffix("\n") { fragment += "\n" }
            fragment += quoteHTML(quoted)
        }
        return PlainTextHTML.wrap(fragment)
    }

    static func quoteHTML(_ quoted: QuotedOriginal) -> String {
        let attribution = PlainTextHTML.escapedLines(BodyEncoder.normalizeLineEndings(quoted.attribution))
        var original = quoted.html.map { HTMLSanitizer.embeddable(BodyEncoder.normalizeLineEndings($0)) } ?? ""
        if original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            original = PlainTextHTML.escapedLines(trimmingTrailingBlankLines(BodyEncoder.normalizeLineEndings(quoted.text)))
        }
        let open = quoted.isForward ? "<div>" : "<blockquote type=\"cite\" style=\"\(quoteStyle)\">"
        let close = quoted.isForward ? "</div>" : "</blockquote>"
        return "<br>\n<div>\(attribution)</div>\n" + (quoted.isForward ? "<br>\n" : "")
            + open + "\n" + original + "\n" + close + "\n"
    }

    private static func trimmingTrailingBlankLines(_ text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        while let last = lines.last, last.allSatisfy({ $0 == " " || $0 == "\t" }) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: - Parts

    static func alternativePart(plain text: String, html document: String, calendar: OutgoingCalendarPart? = nil) -> MIMEPart {
        let plain = BodyEncoder.encodeText(text)
        let html = BodyEncoder.encodeText(document)
        var parts: [MIMEPart] = [
            .leaf(headers: [
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: \(plain.encoding)",
            ], body: Data(plain.body.utf8)),
            .leaf(headers: [
                "Content-Type: text/html; charset=utf-8",
                "Content-Transfer-Encoding: \(html.encoding)",
            ], body: Data(html.body.utf8)),
        ]
        if let calendar {
            // RFC 6047: the calendar object is the last (preferred) alternative, with the
            // method repeated as a Content-Type parameter.
            let method = calendar.method.uppercased().filter { $0.isLetter || $0 == "-" }
            let encoded = BodyEncoder.encodeText(BodyEncoder.normalizeLineEndings(calendar.text))
            parts.append(.leaf(headers: [
                "Content-Type: text/calendar; charset=utf-8; method=\(method)",
                "Content-Transfer-Encoding: \(encoded.encoding)",
            ], body: Data(encoded.body.utf8)))
        }
        return .multipart("alternative", parts)
    }

    static func attachmentPart(_ attachment: OutgoingAttachment) -> MIMEPart {
        var filename = HeaderText.sanitize(attachment.filename).trimmingCharacters(in: .whitespaces)
        if filename.isEmpty { filename = "attachment" }
        let mimeType = mimeType(attachment.mimeType, filename: filename)

        let contentType = MIMEParameter.field("Content-Type", value: mimeType,
                                              parameters: MIMEParameter.tokens("name", value: filename).prefix(1).map { $0 })
        let disposition = MIMEParameter.field("Content-Disposition", value: "attachment",
                                              parameters: MIMEParameter.tokens("filename", value: filename))

        // RFC 2046 section 5.2.1: message/rfc822 may not be base64 encoded. Send it as is
        // when it is already 7bit with CRLF lines; otherwise base64 is the safe fallback.
        if mimeType == "message/rfc822", is7BitMessage(attachment.data) {
            return .leaf(headers: [contentType, disposition, "Content-Transfer-Encoding: 7bit"], body: attachment.data)
        }
        return .leaf(headers: [contentType, disposition, "Content-Transfer-Encoding: base64"],
                     body: Data(BodyEncoder.base64(attachment.data).utf8))
    }

    /// The given MIME type when it is well formed, else one derived from the extension.
    static func mimeType(_ given: String, filename: String) -> String {
        let type = given.trimmingCharacters(in: .whitespaces).lowercased()
        let parts = type.split(separator: "/", omittingEmptySubsequences: false)
        let tokenChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "!#$&-^_.+"))
        if parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy { $0.isASCII && tokenChars.contains($0) } }) {
            return type
        }
        let ext = (filename as NSString).pathExtension
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }

    private static func is7BitMessage(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        var lineLength = 0
        var previous: UInt8 = 0
        for byte in data {
            if byte >= 0x80 || byte == 0 { return false }
            if byte == 0x0A {
                if previous != 0x0D { return false }
                lineLength = 0
            } else if previous == 0x0D {
                return false
            } else {
                lineLength += 1
                if lineLength > 998 { return false }
            }
            previous = byte
        }
        return previous != 0x0D
    }

    // MARK: - Headers

    static func rfc5322Date(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    private static func idDomain(_ domain: String, from address: String) -> String {
        func usable(_ value: String) -> Bool {
            !value.isEmpty && value.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && !"<>@\"()[],;:\\".unicodeScalars.contains($0) }
        }
        let trimmed = domain.trimmingCharacters(in: .whitespaces)
        if usable(trimmed) { return trimmed }
        if let at = address.lastIndex(of: "@") {
            let fromDomain = String(address[address.index(after: at)...]).trimmingCharacters(in: .whitespaces)
            if usable(fromDomain) { return fromDomain }
        }
        return "macal.invalid"
    }

    private static func cleanID(_ id: String) -> String? {
        var value = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("<") { value.removeFirst() }
        if value.hasSuffix(">") { value.removeLast() }
        value = value.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, !value.unicodeScalars.contains(where: { $0.value <= 0x20 || $0 == "<" || $0 == ">" }) else { return nil }
        return value
    }
}

/// A MIME entity: header lines and an already transfer-encoded body.
indirect enum MIMEPart {
    case leaf(headers: [String], body: Data)
    case multipart(String, [MIMEPart])

    /// Header lines and body. Multipart boundaries are chosen after the children are
    /// rendered, so a boundary is never present in any of their bytes.
    func render() -> (headers: [String], body: Data) {
        switch self {
        case .leaf(let headers, let body):
            return (headers, body)
        case .multipart(let subtype, let children):
            let rendered = children.map { child -> Data in
                let (headers, body) = child.render()
                var data = Data(headers.joined(separator: "\r\n").utf8)
                data.append(contentsOf: Array("\r\n\r\n".utf8))
                data.append(body)
                return data
            }
            var boundary: String
            repeat {
                boundary = "=_Macal_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            } while rendered.contains(where: { $0.range(of: Data(boundary.utf8)) != nil })

            var body = Data()
            for child in rendered {
                body.append(contentsOf: Array("--\(boundary)\r\n".utf8))
                body.append(child)
                body.append(contentsOf: Array("\r\n".utf8))
            }
            body.append(contentsOf: Array("--\(boundary)--\r\n".utf8))
            return (["Content-Type: multipart/\(subtype);\r\n boundary=\"\(boundary)\""], body)
        }
    }
}
