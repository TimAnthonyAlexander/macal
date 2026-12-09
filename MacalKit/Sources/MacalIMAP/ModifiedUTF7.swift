import Foundation

/// IMAP modified UTF-7 mailbox names (RFC 3501 section 5.1.3).
/// Note: a name like `A&-B` reads as already encoded (`A&B`), so `mailboxPath` keeps it.
public enum ModifiedUTF7 {
    /// Decodes a mailbox name. `&` starts a modified-base64 run of UTF-16BE ending at `-`;
    /// `&-` is a literal `&`. Malformed runs are kept as they are, so decoding never fails.
    /// Bytes outside `&...-` runs are taken as UTF-8 (servers with UTF8=ACCEPT send UTF-8).
    public static func decode(_ name: String) -> String {
        let bytes = Array(name.utf8)
        var output = ""
        var plainRun: [UInt8] = []
        var index = 0

        func flushPlain() {
            if !plainRun.isEmpty {
                output += String(decoding: plainRun, as: UTF8.self)
                plainRun.removeAll()
            }
        }

        while index < bytes.count {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "&") else {
                plainRun.append(byte)
                index += 1
                continue
            }
            guard let end = bytes[(index + 1)...].firstIndex(of: UInt8(ascii: "-")) else {
                // No terminator: not a valid run, keep the rest as it is.
                plainRun.append(contentsOf: bytes[index...])
                break
            }
            let run = bytes[(index + 1)..<end]
            if run.isEmpty {
                plainRun.append(UInt8(ascii: "&"))
            } else if let decoded = decodeRun(run) {
                flushPlain()
                output += decoded
            } else {
                plainRun.append(contentsOf: bytes[index...end])
            }
            index = end + 1
        }
        flushPlain()
        return output
    }

    /// Encodes a mailbox name. Printable ASCII stays as it is, `&` becomes `&-`, and every run
    /// of other characters becomes `&` + modified base64 of its UTF-16BE + `-`.
    public static func encode(_ name: String) -> String {
        var output = ""
        var pending: [UInt16] = []

        func flushRun() {
            guard !pending.isEmpty else { return }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(pending.count * 2)
            for unit in pending {
                bytes.append(UInt8(unit >> 8))
                bytes.append(UInt8(unit & 0xFF))
            }
            let base64 = Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "/", with: ",")
            output += "&" + base64 + "-"
            pending.removeAll()
        }

        for scalar in name.unicodeScalars {
            if scalar.value >= 0x20, scalar.value <= 0x7E {
                flushRun()
                output += scalar == "&" ? "&-" : String(scalar)
            } else {
                pending.append(contentsOf: String(scalar).utf16)
            }
        }
        flushRun()
        return output
    }

    /// True if `name` is already in modified UTF-7 form: printable ASCII only, and encoding
    /// its decoded form gives it back exactly.
    public static func isEncoded(_ name: String) -> Bool {
        name.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E } && encode(decode(name)) == name
    }

    /// The wire form of a mailbox name given either as a server path (already modified UTF-7,
    /// as in `MailFolder.path`) or as a human-readable name. Encoded names pass through
    /// unchanged; anything else is encoded.
    public static func mailboxPath(_ name: String) -> String {
        isEncoded(name) ? name : encode(name)
    }

    private static func decodeRun(_ run: ArraySlice<UInt8>) -> String? {
        var base64 = String(decoding: run, as: UTF8.self).replacingOccurrences(of: ",", with: "/")
        guard !base64.contains("=") else { return nil }
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64), data.count >= 2 else { return nil }
        let units = stride(from: 0, to: data.count - 1, by: 2).map { offset in
            UInt16(data[data.startIndex + offset]) << 8 | UInt16(data[data.startIndex + offset + 1])
        }
        return String(decoding: units, as: UTF16.self)
    }
}
