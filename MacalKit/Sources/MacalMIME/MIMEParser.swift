import Foundation
import MacalCore

public enum MIMEError: Error, Sendable, Equatable {
    case emptyMessage
    case attachmentNotFound
}

/// Parses raw RFC 5322 / MIME messages into `ParsedMessage`.
///
/// Works on bytes: only headers and text bodies are converted to strings; attachments are
/// located by range and their sizes computed without decoding them.
public enum MIMEParser {
    public static func parse(_ raw: Data) throws -> ParsedMessage {
        guard !raw.isEmpty else { throw MIMEError.emptyMessage }
        let walker = PartWalker(bytes: [UInt8](raw))
        let (headers, result) = walker.walkMessage()
        return ParsedMessage(headers: headers, content: result.content)
    }

    /// Decoded bytes of `content.attachments[index]` of the message `raw` parses to.
    public static func attachmentData(_ raw: Data, index: Int) throws -> Data {
        guard !raw.isEmpty else { throw MIMEError.emptyMessage }
        let walker = PartWalker(bytes: [UInt8](raw))
        let attachments = walker.walkMessage().result.attachments
        guard attachments.indices.contains(index) else { throw MIMEError.attachmentNotFound }
        return walker.decode(attachments[index])
    }

    /// Decoded bytes of the first attachment with this Content-ID (with or without angle
    /// brackets or a "cid:" prefix), for resolving cid: references in HTML.
    public static func attachmentData(_ raw: Data, contentID: String) throws -> Data {
        guard !raw.isEmpty else { throw MIMEError.emptyMessage }
        let wanted = normalizeContentID(contentID)
        let walker = PartWalker(bytes: [UInt8](raw))
        let attachments = walker.walkMessage().result.attachments
        guard let match = attachments.first(where: { $0.info.contentID.map(normalizeContentID) == wanted }) else {
            throw MIMEError.attachmentNotFound
        }
        return walker.decode(match)
    }

    static func normalizeContentID(_ value: String) -> String {
        var id = value.trimmingCharacters(in: .whitespaces)
        if id.lowercased().hasPrefix("cid:") { id = String(id.dropFirst(4)) }
        if id.hasPrefix("<") { id.removeFirst() }
        if id.hasSuffix(">") { id.removeLast() }
        return (id.removingPercentEncoding ?? id).lowercased()
    }
}

// MARK: - Tree walk

struct AttachmentRef {
    var info: AttachmentInfo
    var body: Range<Int>
    var encoding: TransferEncoding
}

/// Text and attachments gathered from a subtree.
struct Collected {
    var plainText: String?
    var html: String?
    var attachments: [AttachmentRef] = []

    var hasText: Bool { plainText != nil || html != nil }

    mutating func append(_ other: Collected) {
        if let text = other.plainText {
            if let existing = plainText {
                plainText = existing.hasSuffix("\n") || existing.isEmpty ? existing + text : existing + "\n" + text
            } else {
                plainText = text
            }
        }
        if let text = other.html {
            html = (html ?? "") + text
        }
        attachments += other.attachments
    }

    var content: MessageContent {
        var infos = attachments.map(\.info)
        if html == nil {
            // Without HTML nothing can display a part inline.
            for index in infos.indices { infos[index].isInline = false }
        }
        return MessageContent(plainText: plainText, html: html, attachments: infos)
    }
}

struct ContentType {
    var type: String
    var subtype: String
    var parameters: [String: String]

    var mimeType: String { "\(type)/\(subtype)" }

    static let textPlain = ContentType(type: "text", subtype: "plain", parameters: [:])
    static let messageRFC822 = ContentType(type: "message", subtype: "rfc822", parameters: [:])

    init(type: String, subtype: String, parameters: [String: String]) {
        self.type = type
        self.subtype = subtype
        self.parameters = parameters
    }

    /// Nil when the header is missing or has no usable type.
    init?(raw: String?) {
        guard let raw else { return nil }
        let parsed = ParameterizedValue(raw)
        let pieces = parsed.value.split(separator: "/", maxSplits: 1)
        guard let first = pieces.first, !first.isEmpty else { return nil }
        let type = String(first).trimmingCharacters(in: .whitespaces)
        var subtype = pieces.count > 1 ? String(pieces[1]).trimmingCharacters(in: .whitespaces) : ""
        if subtype.isEmpty {
            guard type == "text" else { return nil }
            subtype = "plain"
        }
        self.init(type: type, subtype: subtype, parameters: parsed.parameters)
    }
}

struct PartWalker {
    let bytes: [UInt8]

    private static let maxDepth = 40

    private enum Role {
        /// Text parts are message body candidates.
        case body
        /// Everything is an attachment (non-root parts of multipart/related).
        case resource
    }

    func walkMessage() -> (headers: MessageHeaders, result: Collected) {
        let (headers, bodyStart) = HeaderParser.parse(bytes, in: 0..<bytes.count, skipMboxLine: true)
        let result = process(headers: headers, body: bodyStart..<bytes.count, defaultType: .textPlain, role: .body, depth: 0)
        return (headers, result)
    }

    func decode(_ attachment: AttachmentRef) -> Data {
        Data(TransferDecoder.decode(bytes, range: attachment.body, encoding: attachment.encoding))
    }

    private func process(headers: MessageHeaders, body: Range<Int>, defaultType: ContentType, role: Role, depth: Int) -> Collected {
        let contentType = ContentType(raw: headers.rawValue("content-type")) ?? defaultType
        let encoding = TransferEncoding(headerValue: headers.rawValue("content-transfer-encoding"))
        let disposition = headers.rawValue("content-disposition").map(ParameterizedValue.init)

        switch contentType.type {
        case "multipart" where depth < Self.maxDepth:
            return processMultipart(contentType, body: body, role: role, depth: depth)
        case "message" where contentType.subtype == "rfc822" || contentType.subtype == "global":
            return Collected(attachments: [
                attachment(headers: headers, contentType: contentType, disposition: disposition,
                           body: body, encoding: encoding, role: role,
                           filename: messageFilename(body: body, encoding: encoding)),
            ])
        case "text" where contentType.subtype == "plain" || contentType.subtype == "html":
            let isFile = role == .resource || disposition?.value == "attachment" || filename(contentType, disposition) != nil
            guard !isFile else { break }
            let text = decodeText(body: body, encoding: encoding, contentType: contentType)
            return contentType.subtype == "html" ? Collected(html: text) : Collected(plainText: text)
        default:
            break
        }
        return Collected(attachments: [
            attachment(headers: headers, contentType: contentType, disposition: disposition,
                       body: body, encoding: encoding, role: role,
                       filename: filename(contentType, disposition)),
        ])
    }

    private func processMultipart(_ contentType: ContentType, body: Range<Int>, role: Role, depth: Int) -> Collected {
        let boundary = contentType.parameters["boundary"].flatMap { $0.isEmpty ? nil : Array($0.utf8) }
            ?? MultipartSplitter.guessBoundary(bytes, in: body)
        guard let boundary, let ranges = MultipartSplitter.split(bytes, in: body, boundary: boundary) else {
            // No usable boundary: show the body as text rather than lose it.
            return Collected(plainText: decodeText(body: body, encoding: .identity, contentType: .textPlain))
        }

        let childDefault: ContentType = contentType.subtype == "digest" ? .messageRFC822 : .textPlain
        let children = ranges.map { range in
            let (headers, bodyStart) = HeaderParser.parse(bytes, in: range)
            return (headers: headers, body: bodyStart..<range.upperBound)
        }
        func collect(_ index: Int, _ role: Role) -> Collected {
            process(headers: children[index].headers, body: children[index].body,
                    defaultType: childDefault, role: role, depth: depth + 1)
        }

        switch contentType.subtype {
        case "alternative" where role == .body:
            let results = children.indices.map { collect($0, .body) }
            // Prefer the last renderable alternative of each kind.
            let htmlIndex = results.lastIndex { $0.html != nil }
            let plainIndex = results.lastIndex { $0.plainText != nil }
            var collected = Collected()
            collected.html = htmlIndex.flatMap { results[$0].html }
            collected.plainText = plainIndex.flatMap { results[$0].plainText }
            for (index, result) in results.enumerated()
            where index == htmlIndex || index == plainIndex || !result.hasText {
                // Attachments of the chosen alternatives, plus alternatives that are not
                // text at all (text/calendar invitations).
                collected.attachments += result.attachments
            }
            return collected

        case "related" where role == .body:
            let rootIndex = relatedRootIndex(start: contentType.parameters["start"], children: children)
            var collected = Collected()
            for index in children.indices {
                collected.append(collect(index, index == rootIndex ? .body : .resource))
            }
            return collected

        default:
            var collected = Collected()
            for index in children.indices {
                collected.append(collect(index, role))
            }
            return collected
        }
    }

    private func relatedRootIndex(start: String?, children: [(headers: MessageHeaders, body: Range<Int>)]) -> Int {
        guard let start else { return 0 }
        let wanted = MIMEParser.normalizeContentID(start)
        return children.firstIndex { child in
            child.headers.rawValue("content-id").map(MIMEParser.normalizeContentID) == wanted
        } ?? 0
    }

    private func attachment(
        headers: MessageHeaders, contentType: ContentType, disposition: ParameterizedValue?,
        body: Range<Int>, encoding: TransferEncoding, role: Role, filename: String?
    ) -> AttachmentRef {
        let contentID = headers.rawValue("content-id").flatMap { value -> String? in
            var id = value.trimmingCharacters(in: .whitespaces)
            if id.hasPrefix("<") { id.removeFirst() }
            if id.hasSuffix(">") { id.removeLast() }
            id = id.trimmingCharacters(in: .whitespaces)
            return id.isEmpty ? nil : id
        }
        let dispositionType = disposition?.value
        let isInline = contentID != nil && dispositionType != "attachment"
            && (role == .resource || dispositionType == "inline")
        let info = AttachmentInfo(
            filename: filename,
            mimeType: contentType.mimeType,
            size: TransferDecoder.decodedSize(bytes, range: body, encoding: encoding),
            contentID: contentID,
            isInline: isInline
        )
        return AttachmentRef(info: info, body: body, encoding: encoding)
    }

    private func filename(_ contentType: ContentType, _ disposition: ParameterizedValue?) -> String? {
        let raw = disposition?.parameters["filename"] ?? contentType.parameters["name"]
        guard let raw else { return nil }
        let name = HeaderDecoding.decodeEncodedWords(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// "<Subject>.eml" for an attached message, read from the attached message's headers.
    private func messageFilename(body: Range<Int>, encoding: TransferEncoding) -> String {
        let headers: MessageHeaders
        if encoding == .identity {
            headers = HeaderParser.parse(bytes, in: body).headers
        } else {
            let decoded = TransferDecoder.decode(bytes, range: body, encoding: encoding)
            headers = HeaderParser.parse(decoded, in: 0..<decoded.count).headers
        }
        let subject = (headers["subject"] ?? "")
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (subject.isEmpty ? "Message" : subject) + ".eml"
    }

    private func decodeText(body: Range<Int>, encoding: TransferEncoding, contentType: ContentType) -> String {
        let decoded = TransferDecoder.decode(bytes, range: body, encoding: encoding)
        var text = Charset.decode(decoded, charset: contentType.parameters["charset"])
        // "\r\n" is one Character, so look at the scalars.
        if text.unicodeScalars.contains("\r") {
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
        }
        if contentType.subtype == "plain", contentType.parameters["format"]?.lowercased() == "flowed" {
            let delSp = contentType.parameters["delsp"]?.lowercased() == "yes"
            text = FormatFlowed.decode(text, delSp: delSp)
        }
        return text
    }
}

// MARK: - Multipart splitting

enum MultipartSplitter {
    /// Body ranges of the parts in `range`, delimited by "--boundary" lines. Preamble and
    /// epilogue are dropped; a missing close delimiter ends the last part at `range`'s end.
    /// Nil when no delimiter line occurs.
    static func split(_ bytes: [UInt8], in range: Range<Int>, boundary: [UInt8]) -> [Range<Int>]? {
        let delimiter: [UInt8] = [0x2D, 0x2D] + boundary
        var parts: [Range<Int>] = []
        var partStart: Int?
        var closed = false
        let end = range.upperBound

        bytes.withUnsafeBufferPointer { buffer in
            delimiter.withUnsafeBufferPointer { delimiterBuffer in
                guard let base = buffer.baseAddress, let delimiterBase = delimiterBuffer.baseAddress else { return }
                var i = range.lowerBound
                while i < end {
                    guard let hit = memchr(base + i, 0x2D, end - i) else { break }
                    let index = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
                    defer { i = max(i, index + 1) }

                    let atLineStart = index == range.lowerBound || buffer[index - 1] == 0x0A
                    guard atLineStart, index + delimiter.count <= end,
                          memcmp(base + index, delimiterBase, delimiter.count) == 0 else { continue }

                    var j = index + delimiter.count
                    let isClose = j + 1 < end && buffer[j] == 0x2D && buffer[j + 1] == 0x2D
                    if isClose { j += 2 }
                    while j < end, buffer[j] == 0x20 || buffer[j] == 0x09 { j += 1 }
                    guard isClose || j >= end || buffer[j] == 0x0D || buffer[j] == 0x0A else { continue }

                    if let start = partStart {
                        var contentEnd = index
                        if contentEnd > start, buffer[contentEnd - 1] == 0x0A {
                            contentEnd -= 1
                            if contentEnd > start, buffer[contentEnd - 1] == 0x0D { contentEnd -= 1 }
                        }
                        parts.append(start..<max(start, contentEnd))
                    }
                    if isClose {
                        closed = true
                        break
                    }
                    var next = j
                    while next < end, buffer[next] != 0x0A { next += 1 }
                    next = min(next + 1, end)
                    partStart = next
                    i = next
                }
            }
        }

        if !closed, let start = partStart {
            parts.append(start..<end)
        }
        return partStart == nil ? nil : parts
    }

    /// For a multipart without a boundary parameter: the first line starting with "--".
    static func guessBoundary(_ bytes: [UInt8], in range: Range<Int>) -> [UInt8]? {
        var i = range.lowerBound
        let end = range.upperBound
        while i < end {
            var lineEnd = i
            while lineEnd < end, bytes[lineEnd] != 0x0A { lineEnd += 1 }
            var contentEnd = lineEnd
            while contentEnd > i, bytes[contentEnd - 1] == 0x0D || bytes[contentEnd - 1] == 0x20 || bytes[contentEnd - 1] == 0x09 {
                contentEnd -= 1
            }
            if contentEnd - i > 2, bytes[i] == 0x2D, bytes[i + 1] == 0x2D {
                return Array(bytes[(i + 2)..<contentEnd])
            }
            i = lineEnd + 1
        }
        return nil
    }
}
