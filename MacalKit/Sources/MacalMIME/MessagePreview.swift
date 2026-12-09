import Foundation
import MacalCore

/// The short text a message list shows under the subject: the start of the message's own
/// text, with quoted replies, attribution lines and the signature left out, whitespace
/// collapsed into single spaces, at most `maximumLength` characters.
public enum MessagePreview {
    /// The longest preview, in characters.
    public static let maximumLength = 200

    /// The preview of one body part from its first bytes (a partial `BODY.PEEK[<part>]<0.n>`
    /// fetch). `isTruncated` says the part is longer than `bytes`: an encoded group, escape,
    /// multi-byte character, tag or entity cut off at the end is then dropped, not decoded
    /// into garbage.
    public static func preview(
        partial bytes: Data, transferEncoding: String?, charset: String?, isHTML: Bool, isTruncated: Bool
    ) -> String {
        let encoding = TransferEncoding(headerValue: transferEncoding)
        var raw = [UInt8](bytes)
        if isTruncated { raw = dropTruncatedEncoding(raw, encoding: encoding) }
        let decoded = TransferDecoder.decode(raw, range: 0..<raw.count, encoding: encoding)
        var text = isTruncated ? decodeTruncated(decoded, charset: charset) : Charset.decode(decoded, charset: charset)
        if isHTML {
            if isTruncated { text = dropTruncatedHTML(text) }
            text = HTMLText.plainText(text)
        }
        return preview(fromText: text)
    }

    /// The preview of a fully parsed message: its plain text, or its HTML as text when the
    /// plain text gives nothing.
    public static func preview(of content: MessageContent) -> String {
        if let plain = content.plainText {
            let preview = preview(fromText: plain)
            if !preview.isEmpty { return preview }
        }
        if let html = content.html { return preview(fromText: HTMLText.plainText(html)) }
        return ""
    }

    /// Quoted lines (">"), everything from the first attribution line ("On … wrote:",
    /// "Am … schrieb …:"), an "Original Message" or Outlook reply header, or a signature
    /// delimiter on is dropped; whitespace and invisible characters collapse; then the text is
    /// cut to `maximumLength` on a word boundary.
    static func preview(fromText text: String) -> String {
        var kept: [String] = []
        let lines = text.split(omittingEmptySubsequences: true) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        var index = 0
        scan: while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1
            if line.isEmpty || line.hasPrefix(">") { continue }
            if isAttribution(line) { break }
            if line.hasSuffix("wrote:") || line.hasSuffix("schrieb:"), let previous = kept.last,
               previous.hasPrefix("On ") || previous.hasPrefix("Am ") {
                // An attribution wrapped over two lines.
                kept.removeLast()
                break
            }
            if line == "--" || isOriginalMessageMarker(line) { break }
            if line.hasPrefix("From:"), index < lines.count {
                let next = lines[index].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("Sent:") || next.hasPrefix("Date:") { break scan }
            }
            kept.append(line)
        }
        return truncate(collapse(kept.joined(separator: " ")))
    }

    private static func isAttribution(_ line: String) -> Bool {
        if line.hasPrefix("On "), line.hasSuffix("wrote:") { return true }
        if line.hasPrefix("Am "), line.contains(" schrieb "), line.hasSuffix(":") { return true }
        return false
    }

    private static func isOriginalMessageMarker(_ line: String) -> Bool {
        guard line.hasPrefix("---") else { return false }
        let lowered = line.lowercased()
        return lowered.contains("original message") || lowered.contains("ursprüngliche nachricht")
    }

    /// Zero-width and other invisible characters newsletters pad their preheaders with. The
    /// zero-width joiner stays: emoji sequences need it.
    private static let invisible: Set<Unicode.Scalar> = [
        "\u{00AD}", "\u{034F}", "\u{200B}", "\u{200C}", "\u{200E}", "\u{200F}", "\u{2060}", "\u{FEFF}",
    ]

    private static func collapse(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if invisible.contains(scalar) { continue }
            if scalar.properties.isWhitespace || scalar.value < 0x20 {
                pendingSpace = !scalars.isEmpty
                continue
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// At most `maximumLength` characters, cut at the last space if one is in the last
    /// quarter, otherwise mid-word.
    private static func truncate(_ text: String) -> String {
        guard text.count > maximumLength else { return text }
        let end = text.index(text.startIndex, offsetBy: maximumLength)
        if text[end] == " " { return String(text[..<end]) }
        let prefix = text[..<end]
        if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) >= maximumLength * 3 / 4 {
            return String(prefix[..<space])
        }
        return String(prefix)
    }

    // MARK: - Truncated input

    private static func isBase64Alphabet(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F: true
        default: false
        }
    }

    /// Base64: everything after the last complete 4-character group. Quoted-printable: a
    /// trailing "=" or "=X" (an escape cut in half).
    static func dropTruncatedEncoding(_ bytes: [UInt8], encoding: TransferEncoding) -> [UInt8] {
        switch encoding {
        case .identity:
            return bytes
        case .base64:
            var count = 0
            var cut = 0
            for (index, byte) in bytes.enumerated() {
                if byte == 0x3D { return bytes }  // Padding: the data ends here anyway.
                guard isBase64Alphabet(byte) else { continue }
                count += 1
                if count % 4 == 0 { cut = index + 1 }
            }
            return Array(bytes[..<cut])
        case .quotedPrintable:
            if bytes.last == 0x3D { return Array(bytes.dropLast()) }
            if bytes.count >= 2, bytes[bytes.count - 2] == 0x3D, TransferDecoder.hexValue(bytes[bytes.count - 1]) != nil {
                return Array(bytes.dropLast(2))
            }
            return bytes
        }
    }

    private static let utf8Names: Set<String> = [
        "utf-8", "utf8", "us-ascii", "ascii", "ansi_x3.4-1968", "unicode-1-1-utf-8",
    ]

    private static let singleByteNames: Set<String> = [
        "iso-8859-1", "iso8859-1", "iso_8859-1", "latin1", "latin-1", "l1", "windows-1252", "cp1252", "x-cp1252",
    ]

    /// Like `Charset.decode`, but a multi-byte character cut off at the end is dropped.
    static func decodeTruncated(_ bytes: [UInt8], charset: String?) -> String {
        let name = Charset.normalizedName(charset)
        if name == nil || utf8Names.contains(name!) {
            return Charset.decode(dropIncompleteUTF8Tail(bytes), charset: charset)
        }
        if singleByteNames.contains(name!) { return Charset.decode(bytes, charset: charset) }
        if let encoding = Charset.encoding(forIANAName: name!) {
            for drop in 0...min(3, bytes.count) {
                if let text = String(bytes: bytes.dropLast(drop), encoding: encoding) { return text }
            }
        }
        return Charset.decode(dropIncompleteUTF8Tail(bytes), charset: charset)
    }

    /// Drops a UTF-8 sequence at the end that is missing continuation bytes.
    static func dropIncompleteUTF8Tail(_ bytes: [UInt8]) -> [UInt8] {
        var index = bytes.count - 1
        let lowest = max(bytes.count - 4, 0)
        while index >= lowest {
            let byte = bytes[index]
            if byte & 0xC0 != 0x80 {
                let length = switch byte {
                case 0xC0...0xDF: 2
                case 0xE0...0xEF: 3
                case 0xF0...0xF7: 4
                default: 1
                }
                return bytes.count - index < length ? Array(bytes[..<index]) : bytes
            }
            index -= 1
        }
        return bytes
    }

    /// Cuts the HTML at an element whose content is not text (head, script, style, title)
    /// or a comment that was opened but not closed, then drops a tag or entity cut in half.
    static func dropTruncatedHTML(_ html: String) -> String {
        var text = html
        let unclosed: [(open: Regex<Substring>, close: Regex<Substring>)] = [
            (/(?i)<head\b/, /(?i)<\/head\s*>/),
            (/(?i)<script\b/, /(?i)<\/script\s*>/),
            (/(?i)<style\b/, /(?i)<\/style\s*>/),
            (/(?i)<title\b/, /(?i)<\/title\s*>/),
        ]
        for element in unclosed {
            if let open = text.ranges(of: element.open).last,
               text[open.upperBound...].firstMatch(of: element.close) == nil {
                text = String(text[..<open.lowerBound])
            }
        }
        if let open = text.ranges(of: "<!--").last, text[open.upperBound...].range(of: "-->") == nil {
            text = String(text[..<open.lowerBound])
        }
        if let open = text.lastIndex(of: "<"), !text[open...].contains(">") {
            text = String(text[..<open])
        }
        if let entity = text.firstMatch(of: /&#?[A-Za-z0-9]{0,10}$/) {
            text = String(text[..<entity.range.lowerBound])
        }
        return text
    }
}
