import CoreFoundation
import Foundation

/// Turns body and parameter bytes into text. Never fails: a declared charset is tried
/// first, then UTF-8, then Windows-1252, which maps every byte.
enum Charset {
    static func decode(_ bytes: [UInt8], charset: String?) -> String {
        if bytes.isEmpty { return "" }
        let name = normalizedName(charset)
        switch name {
        case nil, "utf-8", "utf8", "us-ascii", "ascii", "ansi_x3.4-1968", "unicode-1-1-utf-8":
            return decodeUTF8(bytes)
        case "iso-8859-1", "iso8859-1", "iso_8859-1", "latin1", "latin-1", "l1",
             "windows-1252", "cp1252", "x-cp1252":
            return windows1252(bytes)
        case let name?:
            if let encoding = encoding(forIANAName: name),
               let text = String(bytes: bytes, encoding: encoding) {
                return text
            }
            if let text = String(bytes: bytes, encoding: .utf8) { return text }
            return windows1252(bytes)
        }
    }

    /// Strict UTF-8; on failure, lossy UTF-8 if the bytes contain real multibyte sequences
    /// (a mostly-UTF-8 text with a stray byte), otherwise Windows-1252 (mislabeled Latin text).
    static func decodeUTF8(_ bytes: [UInt8]) -> String {
        if let text = String(bytes: bytes, encoding: .utf8) { return text }
        let lossy = String(decoding: bytes, as: UTF8.self)
        if lossy.unicodeScalars.contains(where: { $0.value > 0x7F && $0.value != 0xFFFD }) {
            return lossy
        }
        return windows1252(bytes)
    }

    private static func normalizedName(_ charset: String?) -> String? {
        guard let charset else { return nil }
        let name = charset
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            .lowercased()
        return name.isEmpty ? nil : name
    }

    static func encoding(forIANAName name: String) -> String.Encoding? {
        let mapped: String = switch name {
        case "gb2312", "gbk", "x-gbk", "cp936", "euc-cn": "gb18030"
        case "ks_c_5601-1987", "ks_c_5601": "euc-kr"
        case "sjis", "shift-jis", "x-sjis": "shift_jis"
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

    static func windows1252(_ bytes: [UInt8]) -> String {
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            let value = (0x80...0x9F).contains(byte) ? windows1252High[Int(byte - 0x80)] : UInt32(byte)
            scalars.append(Unicode.Scalar(value) ?? "\u{FFFD}")
        }
        return String(scalars)
    }
}
