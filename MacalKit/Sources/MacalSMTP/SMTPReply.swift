import Foundation

/// A complete (possibly multi-line) SMTP reply.
struct SMTPReply: Sendable, Hashable {
    var code: Int
    /// The text of each line, without the code and separator.
    var lines: [String]

    var text: String { lines.joined(separator: "\n") }
    var isPositiveCompletion: Bool { (200..<300).contains(code) }
}

/// Assembles reply lines (`250-...` continuation, `250 ...` final) into `SMTPReply` values.
struct SMTPReplyParser {
    private var code: Int?
    private var lines: [String] = []
    static let maxLinesPerReply = 1000

    var hasPartialReply: Bool { code != nil }

    /// Feeds one line without its line ending. Returns a reply when `line` completes one.
    mutating func feed(_ line: String) throws(SMTPError) -> SMTPReply? {
        let bytes = Array(line.utf8)
        guard bytes.count >= 3, bytes[0..<3].allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else {
            throw .protocolViolation("malformed reply line")
        }
        let lineCode = Int(bytes[0] - UInt8(ascii: "0")) * 100
            + Int(bytes[1] - UInt8(ascii: "0")) * 10
            + Int(bytes[2] - UInt8(ascii: "0"))
        let isFinal: Bool
        if bytes.count == 3 {
            isFinal = true
        } else if bytes[3] == UInt8(ascii: " ") {
            isFinal = true
        } else if bytes[3] == UInt8(ascii: "-") {
            isFinal = false
        } else {
            throw .protocolViolation("malformed reply line")
        }
        if let code, code != lineCode {
            throw .protocolViolation("reply code changed within a multi-line reply")
        }
        code = lineCode
        lines.append(bytes.count > 4 ? String(decoding: bytes[4...], as: UTF8.self) : "")
        guard lines.count <= Self.maxLinesPerReply else { throw .protocolViolation("reply too long") }
        guard isFinal else { return nil }
        let reply = SMTPReply(code: lineCode, lines: lines)
        code = nil
        lines = []
        return reply
    }
}

/// What the server announced in its EHLO reply.
struct SMTPCapabilities: Sendable, Hashable {
    var authMechanisms: [String] = []
    var startTLS = false
    var eightBitMIME = false
    var smtpUTF8 = false
    var pipelining = false
    /// The SIZE limit in bytes; 0 means "SIZE supported, no fixed limit". `nil` if SIZE is not offered.
    var maxSize: Int?

    init() {}

    init(ehlo reply: SMTPReply) {
        // The first line is the server's greeting name, the rest are extensions.
        for line in reply.lines.dropFirst() {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let first = words.first else { continue }
            let keyword = first.uppercased()
            switch keyword {
            case "AUTH":
                authMechanisms += words.dropFirst().map { $0.uppercased() }
            case "STARTTLS": startTLS = true
            case "8BITMIME": eightBitMIME = true
            case "SMTPUTF8": smtpUTF8 = true
            case "PIPELINING": pipelining = true
            case "SIZE": maxSize = words.count > 1 ? Int(words[1]) ?? 0 : 0
            default:
                // Old servers announce "AUTH=LOGIN PLAIN".
                if keyword.hasPrefix("AUTH=") {
                    authMechanisms += [String(keyword.dropFirst(5))] + words.dropFirst().map { $0.uppercased() }
                }
            }
        }
        var seen = Set<String>()
        authMechanisms = authMechanisms.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
