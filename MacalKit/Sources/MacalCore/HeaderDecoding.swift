import CoreFoundation
import Foundation

/// Decoding of header text shared by the IMAP layer (ENVELOPE fields) and the MIME parser.
/// Owned by the MIME workstream; the IMAP workstream only calls it.
public enum HeaderDecoding {
    /// Decodes RFC 2047 encoded-words (`=?charset?B|Q?...?=`) in a header value and
    /// unfolds whitespace. Undecodable words are left as they are.
    ///
    /// Adjacent encoded-words separated only by whitespace are joined without that
    /// whitespace. Consecutive words in the same charset are decoded together, so a
    /// multibyte character split across two words survives.
    public static func decodeEncodedWords(_ value: String) -> String {
        let bytes = unfold(Array(value.utf8))
        guard containsMarker(bytes) else {
            return String(decoding: bytes, as: UTF8.self)
        }

        var segments: [Segment] = []
        var textStart = 0
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0x3D, bytes[i + 1] == 0x3F, let word = parseWord(bytes, at: i) {
                if textStart < i { segments.append(.text(textStart..<i)) }
                segments.append(.word(charset: word.charset, bytes: word.decoded, source: i..<word.end))
                i = word.end
                textStart = i
            } else {
                i += 1
            }
        }
        if textStart < bytes.count { segments.append(.text(textStart..<bytes.count)) }

        var output = ""
        var k = 0
        while k < segments.count {
            switch segments[k] {
            case .text(let range):
                let betweenWords = k > 0 && k + 1 < segments.count
                    && segments[k - 1].isWord && segments[k + 1].isWord
                if !(betweenWords && isAllWhitespace(bytes[range])) {
                    output += String(decoding: bytes[range], as: UTF8.self)
                }
                k += 1
            case .word(let charset, let decoded, let source):
                var run = decoded
                var end = source.upperBound
                var j = k + 1
                while j < segments.count {
                    var next = j
                    if case .text(let range) = segments[next], isAllWhitespace(bytes[range]),
                       next + 1 < segments.count, segments[next + 1].isWord {
                        next += 1
                    }
                    guard case .word(let otherCharset, let otherBytes, let otherSource) = segments[next],
                          otherCharset == charset else { break }
                    run += otherBytes
                    end = otherSource.upperBound
                    j = next + 1
                }
                if let text = decode(run, charset: charset) {
                    output += text
                } else {
                    output += String(decoding: bytes[source.lowerBound..<end], as: UTF8.self)
                }
                k = j
            }
        }
        return output
    }

    /// Decodes raw header bytes whose charset is unknown: UTF-8 first, then Windows-1252
    /// (a superset of ISO-8859-1 for printable characters). Never fails.
    public static func decodeHeaderBytes(_ bytes: Data) -> String {
        if let text = String(data: bytes, encoding: .utf8) { return text }
        return windows1252(bytes)
    }

    // MARK: - Encoded words

    private enum Segment {
        case text(Range<Int>)
        case word(charset: String, bytes: [UInt8], source: Range<Int>)

        var isWord: Bool {
            if case .word = self { return true }
            return false
        }
    }

    private static func containsMarker(_ bytes: [UInt8]) -> Bool {
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0x3D, bytes[i + 1] == 0x3F { return true }
            i += 1
        }
        return false
    }

    /// Parses `=?charset?enc?text?=` starting at `start`. Nil when the word is malformed.
    private static func parseWord(_ bytes: [UInt8], at start: Int) -> (charset: String, decoded: [UInt8], end: Int)? {
        let n = bytes.count
        var j = start + 2
        let charsetStart = j
        while j < n, bytes[j] != 0x3F {
            if bytes[j] <= 0x20 || bytes[j] >= 0x7F { return nil }
            j += 1
        }
        guard j < n, j > charsetStart else { return nil }
        var charset = String(decoding: bytes[charsetStart..<j], as: UTF8.self).lowercased()
        // RFC 2231 section 5 allows a language suffix: =?utf-8*en?Q?...?=
        if let star = charset.firstIndex(of: "*") { charset = String(charset[..<star]) }
        guard !charset.isEmpty else { return nil }
        j += 1
        guard j + 1 < n, bytes[j + 1] == 0x3F else { return nil }
        let encoding = bytes[j] | 0x20
        guard encoding == 0x62 || encoding == 0x71 else { return nil }
        j += 2
        let textStart = j
        while j < n, bytes[j] != 0x3F {
            if bytes[j] <= 0x20 || bytes[j] >= 0x7F { return nil }
            j += 1
        }
        guard j + 1 < n, bytes[j + 1] == 0x3D else { return nil }
        let text = bytes[textStart..<j]
        let decoded = encoding == 0x62 ? decodeBase64(text) : decodeQ(text)
        guard let decoded else { return nil }
        return (charset, decoded, j + 2)
    }

    private static func decodeBase64(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        var output: [UInt8] = []
        output.reserveCapacity(text.count * 3 / 4)
        var accumulator: UInt32 = 0
        var count = 0
        var sawPadding = false
        for byte in text {
            let value: UInt32
            switch byte {
            case 0x41...0x5A: value = UInt32(byte - 0x41)
            case 0x61...0x7A: value = UInt32(byte - 0x61 + 26)
            case 0x30...0x39: value = UInt32(byte - 0x30 + 52)
            case 0x2B: value = 62
            case 0x2F: value = 63
            case 0x3D:
                sawPadding = true
                continue
            default:
                return nil
            }
            if sawPadding { return nil }
            accumulator = accumulator << 6 | value
            count += 1
            if count == 4 {
                output.append(UInt8(truncatingIfNeeded: accumulator >> 16))
                output.append(UInt8(truncatingIfNeeded: accumulator >> 8))
                output.append(UInt8(truncatingIfNeeded: accumulator))
                accumulator = 0
                count = 0
            }
        }
        switch count {
        case 2: output.append(UInt8(truncatingIfNeeded: accumulator >> 4))
        case 3:
            output.append(UInt8(truncatingIfNeeded: accumulator >> 10))
            output.append(UInt8(truncatingIfNeeded: accumulator >> 2))
        case 1: return nil
        default: break
        }
        return output
    }

    private static func decodeQ(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        var output: [UInt8] = []
        output.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let byte = text[i]
            if byte == 0x5F {
                output.append(0x20)
            } else if byte == 0x3D, i + 2 < text.endIndex,
                      let high = hexValue(text[i + 1]), let low = hexValue(text[i + 2]) {
                output.append(high << 4 | low)
                i += 2
            } else {
                output.append(byte)
            }
            i += 1
        }
        return output
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    // MARK: - Whitespace

    /// Removes folding line breaks. A line break followed by whitespace (or at the end) is
    /// dropped; any other stray CR or LF becomes a space.
    private static func unfold(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.contains(where: { $0 == 0x0D || $0 == 0x0A }) else { return bytes }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte == 0x0D || byte == 0x0A {
                var j = i
                while j < bytes.count, bytes[j] == 0x0D || bytes[j] == 0x0A { j += 1 }
                if j < bytes.count, bytes[j] != 0x20, bytes[j] != 0x09, !output.isEmpty {
                    output.append(0x20)
                }
                i = j
            } else {
                output.append(byte)
                i += 1
            }
        }
        return output
    }

    private static func isAllWhitespace(_ bytes: ArraySlice<UInt8>) -> Bool {
        bytes.allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    // MARK: - Charsets

    /// Decodes bytes in a named charset. Unknown or failing charsets fall back to UTF-8,
    /// then Windows-1252, so decodable bytes always give text.
    private static func decode(_ bytes: [UInt8], charset: String) -> String? {
        let name = charset.trimmingCharacters(in: .whitespaces).lowercased()
        switch name {
        case "utf-8", "utf8", "us-ascii", "ascii":
            break
        case "iso-8859-1", "iso8859-1", "latin1", "latin-1", "windows-1252", "cp1252":
            return windows1252(bytes)
        default:
            if let encoding = encoding(forIANAName: name),
               let text = String(bytes: bytes, encoding: encoding) {
                return text
            }
        }
        if let text = String(bytes: bytes, encoding: .utf8) { return text }
        return windows1252(bytes)
    }

    private static func encoding(forIANAName name: String) -> String.Encoding? {
        let mapped: String = switch name {
        case "gb2312", "gbk", "x-gbk", "cp936": "gb18030"
        case "ks_c_5601-1987": "euc-kr"
        default: name
        }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(mapped as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// Windows-1252 code points for bytes 0x80 through 0x9F. Undefined bytes map to the
    /// C1 control with the same value, as ISO-8859-1 would.
    private static let windows1252High: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    private static func windows1252(_ bytes: some Sequence<UInt8>) -> String {
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            let value = (0x80...0x9F).contains(byte) ? windows1252High[Int(byte - 0x80)] : UInt32(byte)
            scalars.append(Unicode.Scalar(value) ?? "\u{FFFD}")
        }
        return String(scalars)
    }
}
