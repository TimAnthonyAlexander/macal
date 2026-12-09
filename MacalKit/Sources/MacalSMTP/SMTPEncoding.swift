import Foundation
import NIOCore

/// Pure helpers for the SMTP wire format.
enum SMTPEncoding {
    private static let cr = UInt8(ascii: "\r")
    private static let lf = UInt8(ascii: "\n")
    private static let dot = UInt8(ascii: ".")

    /// Converts every line ending (CRLF, lone LF, lone CR) to CRLF and makes sure the
    /// message ends with CRLF.
    static func normalizeLineEndings(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count + data.count / 40 + 2)
        var previousWasCR = false
        for byte in data {
            if byte == lf {
                if !previousWasCR { out.append(cr) }
                out.append(lf)
                previousWasCR = false
            } else {
                if previousWasCR { out.append(lf) }
                if byte == cr {
                    out.append(cr)
                    previousWasCR = true
                } else {
                    out.append(byte)
                    previousWasCR = false
                }
            }
        }
        if previousWasCR { out.append(lf) }
        if !out.isEmpty && !out.ends(with: [cr, lf]) { out.append(contentsOf: [cr, lf]) }
        return out
    }

    /// Doubles the leading dot of every line (RFC 5321 4.5.2). Expects CRLF line endings.
    static func dotStuff(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count + 16)
        var atLineStart = true
        var previous: UInt8 = 0
        for byte in data {
            if atLineStart && byte == dot { out.append(dot) }
            out.append(byte)
            atLineStart = previous == cr && byte == lf
            previous = byte
        }
        return out
    }

    /// The bytes sent after a 354 reply: normalized, dot-stuffed, and terminated with `.CRLF`.
    static func dataPayload(for normalized: Data) -> Data {
        var payload = dotStuff(normalized)
        payload.append(contentsOf: Array(".\r\n".utf8))
        return payload
    }

    static func containsEightBit(_ data: Data) -> Bool {
        data.contains { $0 >= 0x80 }
    }

    /// The header section of a normalized message (everything before the first empty line).
    static func headerSection(of normalized: Data) -> Data {
        if let range = normalized.firstRange(of: Data("\r\n\r\n".utf8)) {
            return normalized[normalized.startIndex..<range.lowerBound]
        }
        return normalized
    }

    /// Validates an address for use inside `<...>` in MAIL FROM / RCPT TO.
    static func validatedPath(_ address: String) throws(SMTPError) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("@"),
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0 == "<" || $0 == ">" || $0.value == 0x7F })
        else { throw .invalidAddress(address) }
        return trimmed
    }

    // MARK: - SASL

    static func plainResponse(username: String, password: String) -> String {
        Data(("\u{0}" + username + "\u{0}" + password).utf8).base64EncodedString()
    }

    static func xoauth2Response(username: String, accessToken: String) -> String {
        Data(("user=" + username + "\u{1}auth=Bearer " + accessToken + "\u{1}\u{1}").utf8).base64EncodedString()
    }

    static func base64(_ string: String) -> String {
        Data(string.utf8).base64EncodedString()
    }

    /// Decodes a base64 server challenge, falling back to the raw text.
    static func decodeChallenge(_ text: String) -> String {
        guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespaces)) else { return text }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - EHLO

    /// The EHLO argument: the host name if it is a real FQDN, otherwise an address literal
    /// for the local socket address. Never the raw computer name ("MacBook Pro M3" gets 501).
    static func ehloDomain(hostName: String?, localAddress: SocketAddress?) -> String {
        if let hostName, isValidFQDN(hostName) { return hostName }
        if let localAddress, let ip = localAddress.ipAddress {
            switch localAddress {
            case .v4: return "[\(ip)]"
            case .v6:
                let withoutZone = ip.split(separator: "%").first.map(String.init) ?? ip
                if withoutZone.hasPrefix("::ffff:"), withoutZone.contains(".") {
                    return "[\(withoutZone.dropFirst(7))]"
                }
                return "[IPv6:\(withoutZone)]"
            default: break
            }
        }
        return "[127.0.0.1]"
    }

    static func isValidFQDN(_ name: String) -> Bool {
        let host = name.hasSuffix(".") ? String(name.dropLast()) : name
        guard host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard (1...63).contains(label.utf8.count),
                  label.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D }),
                  label.first != "-", label.last != "-"
            else { return false }
        }
        guard let tld = labels.last, !tld.allSatisfy(\.isNumber) else { return false }
        // mDNS names ("Tims-MacBook.local") are not resolvable FQDNs and leak the computer name.
        return tld.lowercased() != "local"
    }

    static func localHostName() -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }
}

private extension Data {
    func ends(with suffix: [UInt8]) -> Bool {
        count >= suffix.count && Array(self.suffix(suffix.count)) == suffix
    }
}
