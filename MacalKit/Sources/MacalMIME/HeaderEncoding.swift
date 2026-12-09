import Foundation
import MacalCore

/// Builds one header field folded at 78 octets. Tokens are never broken; encoded-words
/// are sized to the room left on the current line.
struct HeaderFolder {
    static let lineLimit = 78
    /// RFC 2047 section 2: an encoded-word is at most 75 characters.
    static let maxEncodedWord = 75

    private var lines: [String] = []
    private var line: String
    private var hasContent = false

    init(_ name: String) {
        line = name + ":"
    }

    var text: String { (lines + [line]).joined(separator: "\r\n") }

    /// Appends a token preceded by a space, folding before it when it does not fit.
    /// An empty token (from a run of spaces) is never a fold point, so no line is all whitespace.
    mutating func append(_ token: String) {
        if hasContent, !token.isEmpty, line.utf8.count + 1 + token.utf8.count > Self.lineLimit {
            fold()
        }
        line += " " + token
        hasContent = true
    }

    /// Appends text as UTF-8 encoded-words separated by folding whitespace.
    /// `phrase` restricts Q encoding to the characters RFC 2047 section 5(3) allows in a phrase.
    mutating func appendEncoded(_ text: String, phrase: Bool) {
        let useQ = EncodedWord.qLength(text.utf8, phrase: phrase) <= EncodedWord.bLength(text.utf8.count)
        var characters = Substring(text)
        repeat {
            var room = Self.lineLimit - line.utf8.count - 1
            if hasContent, room < EncodedWord.overhead + 12 {
                fold()
                room = Self.lineLimit - 1
            }
            var budget = min(room, Self.maxEncodedWord) - EncodedWord.overhead
            var (chunk, rest) = EncodedWord.take(characters, budget: budget, useQ: useQ, phrase: phrase)
            var word = EncodedWord.encode(chunk, useQ: useQ, phrase: phrase)
            if hasContent, word.utf8.count > room, room < Self.lineLimit - 1 {
                // One character (an emoji sequence) too long for what is left of this line.
                fold()
                budget = min(Self.lineLimit - 1, Self.maxEncodedWord) - EncodedWord.overhead
                (chunk, rest) = EncodedWord.take(characters, budget: budget, useQ: useQ, phrase: phrase)
                word = EncodedWord.encode(chunk, useQ: useQ, phrase: phrase)
            }
            line += " " + word
            hasContent = true
            characters = rest
        } while !characters.isEmpty
    }

    private mutating func fold() {
        lines.append(line)
        line = ""
    }
}

enum EncodedWord {
    /// "=?UTF-8?Q?" plus "?=".
    static let overhead = 12

    static func bLength(_ byteCount: Int) -> Int { (byteCount + 2) / 3 * 4 }

    static func qLength(_ bytes: some Sequence<UInt8>, phrase: Bool) -> Int {
        bytes.reduce(0) { $0 + (isQLiteral($1, phrase: phrase) || $1 == 0x20 ? 1 : 3) }
    }

    static func isQLiteral(_ byte: UInt8, phrase: Bool) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        case 0x21, 0x2A, 0x2B, 0x2D, 0x2F: true // ! * + - /
        case 0x22...0x7E where !phrase: byte != 0x3D && byte != 0x3F && byte != 0x5F // not = ? _
        default: false
        }
    }

    /// The longest prefix of whole characters whose encoded text fits `budget`, at least one character.
    static func take(_ text: Substring, budget: Int, useQ: Bool, phrase: Bool) -> (Substring, Substring) {
        var end = text.startIndex
        var bytes = 0
        var qCost = 0
        while end < text.endIndex {
            let utf8 = text[end].utf8
            let cost = useQ ? qCost + qLength(utf8, phrase: phrase) : bLength(bytes + utf8.count)
            if cost > budget, end > text.startIndex { break }
            bytes += utf8.count
            qCost = useQ ? cost : qCost
            end = text.index(after: end)
        }
        return (text[..<end], text[end...])
    }

    static func encode(_ text: Substring, useQ: Bool, phrase: Bool) -> String {
        if !useQ {
            return "=?UTF-8?B?" + Data(text.utf8).base64EncodedString() + "?="
        }
        var output = "=?UTF-8?Q?"
        for byte in text.utf8 {
            if byte == 0x20 {
                output += "_"
            } else if isQLiteral(byte, phrase: phrase) {
                output.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                output += Hex.escape(byte, prefix: "=")
            }
        }
        return output + "?="
    }
}

enum Hex {
    private static let digits = Array("0123456789ABCDEF".unicodeScalars)

    static func escape(_ byte: UInt8, prefix: String) -> String {
        var text = prefix
        text.unicodeScalars.append(digits[Int(byte >> 4)])
        text.unicodeScalars.append(digits[Int(byte & 0x0F)])
        return text
    }
}

enum HeaderText {
    /// Removes characters that could end or corrupt a header line.
    static func sanitize(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return text }
        var output = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\t" {
                output.append(" ")
            } else if scalar.value >= 0x20, scalar.value != 0x7F {
                output.append(scalar)
            }
        }
        return String(output)
    }

    /// Unstructured text (Subject) is sent as plain words when it is printable ASCII with
    /// no word too long to fold and nothing that would read as an encoded-word.
    static func needsEncoding(_ text: String, maxWord: Int) -> Bool {
        if text.contains("=?") { return true }
        if text.utf8.contains(where: { $0 < 0x20 || $0 > 0x7E }) { return true }
        return text.split(separator: " ").contains { $0.utf8.count > maxWord }
    }

    static func appendUnstructured(_ text: String, to folder: inout HeaderFolder) {
        let text = sanitize(text)
        if needsEncoding(text, maxWord: HeaderFolder.lineLimit - 2) {
            folder.appendEncoded(text, phrase: false)
        } else {
            for word in text.split(separator: " ", omittingEmptySubsequences: false) {
                folder.append(String(word))
            }
        }
    }
}

enum AddressFormatter {
    static let atextSpecials = Set("!#$%&'*+-/=?^_`{|}~".unicodeScalars)

    static func isAtext(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        default: atextSpecials.contains(scalar) || scalar.value > 0x7F
        }
    }

    /// The address as it goes inside angle brackets, with the local part quoted when it is
    /// not a dot-atom. Throws for anything that cannot be a mailbox.
    static func addrSpec(_ raw: String) throws -> String {
        let address = raw.trimmingCharacters(in: .whitespaces)
        guard let at = address.lastIndex(of: "@") else { throw MessageBuilderError.invalidAddress(raw) }
        let local = String(address[..<at])
        let domain = String(address[address.index(after: at)...])
        guard !local.isEmpty, !domain.isEmpty,
              !domain.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || "<>\"(),;:\\@".unicodeScalars.contains($0) }),
              !address.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" })
        else { throw MessageBuilderError.invalidAddress(raw) }

        if local.count >= 2, local.hasPrefix("\""), local.hasSuffix("\"") {
            return address
        }
        if isDotAtom(local) {
            return local + "@" + domain
        }
        return quoted(local) + "@" + domain
    }

    static func isDotAtom(_ text: String) -> Bool {
        let atoms = text.split(separator: ".", omittingEmptySubsequences: false)
        return atoms.allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy(isAtext) }
    }

    static func quoted(_ text: String) -> String {
        var output = "\""
        for character in text {
            if character == "\"" || character == "\\" { output.append("\\") }
            output.append(character)
        }
        return output + "\""
    }

    /// Appends "Name <addr>" (or a bare address) to the folder; `separator` is glued to the end.
    static func append(_ address: EmailAddress, separator: String, to folder: inout HeaderFolder) throws {
        let spec = try addrSpec(address.address)
        let name = HeaderText.sanitize(address.name ?? "").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            folder.append(spec + separator)
            return
        }
        if HeaderText.needsEncoding(name, maxWord: 60) || name.utf8.count > 70 {
            folder.appendEncoded(name, phrase: true)
        } else if name.unicodeScalars.allSatisfy({ isAtext($0) || $0 == " " }), !name.contains("  ") {
            for word in name.split(separator: " ") { folder.append(String(word)) }
        } else {
            folder.append(quoted(name))
        }
        folder.append("<" + spec + ">" + separator)
    }

    static func field(_ name: String, _ addresses: [EmailAddress]) throws -> String {
        var folder = HeaderFolder(name)
        for (index, address) in addresses.enumerated() {
            try append(address, separator: index == addresses.count - 1 ? "" : ",", to: &folder)
        }
        return folder.text
    }
}

/// RFC 2231 / RFC 2045 parameters for Content-Type and Content-Disposition.
enum MIMEParameter {
    private static let attrChars = Set("!#$&+-.^_`|~".unicodeScalars)

    /// A printable ASCII stand-in for a file name, for clients that do not read RFC 2231.
    static func asciiFallback(_ name: String) -> String {
        let latin = name.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? name
        var output = String.UnicodeScalarView()
        for scalar in latin.unicodeScalars {
            let printable = scalar.value >= 0x20 && scalar.value < 0x7F && scalar != "\"" && scalar != "\\"
            output.append(printable ? scalar : "_")
        }
        // Short enough that `filename="..."` fits on a folded line; the full name then
        // travels in `filename*`.
        let result = String(output)
        let limit = 56
        guard result.count > limit else { return result }
        let ext = (result as NSString).pathExtension
        guard !ext.isEmpty, ext.count <= 10 else { return String(result.prefix(limit)) }
        return String(result.prefix(limit - ext.count - 1)) + "." + ext
    }

    /// `filename="..."` plus, when the name is not short printable ASCII, `filename*` (split
    /// into RFC 2231 continuations when long). Each element is one unbreakable token.
    static func tokens(_ parameter: String, value: String) -> [String] {
        let fallback = asciiFallback(value)
        var tokens = ["\(parameter)=\"\(fallback)\""]
        guard fallback != value else { return tokens }

        var pieces: [String] = []
        var current = ""
        let limit = 48
        for character in value {
            let encoded = percentEncode(character)
            if !current.isEmpty, current.utf8.count + encoded.utf8.count > limit {
                pieces.append(current)
                current = ""
            }
            current += encoded
        }
        pieces.append(current)

        if pieces.count == 1 {
            tokens.append("\(parameter)*=UTF-8''\(pieces[0])")
        } else {
            for (index, piece) in pieces.enumerated() {
                tokens.append("\(parameter)*\(index)*=" + (index == 0 ? "UTF-8''" : "") + piece)
            }
        }
        return tokens
    }

    static func percentEncode(_ character: Character) -> String {
        var output = ""
        for byte in String(character).utf8 {
            let scalar = Unicode.Scalar(byte)
            let plain = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A) || (byte < 0x80 && attrChars.contains(scalar))
            if plain {
                output.unicodeScalars.append(scalar)
            } else {
                output += Hex.escape(byte, prefix: "%")
            }
        }
        return output
    }

    /// A header like `Content-Disposition: attachment; filename=...`, folded.
    static func field(_ name: String, value: String, parameters: [String]) -> String {
        var folder = HeaderFolder(name)
        folder.append(parameters.isEmpty ? value : value + ";")
        for (index, parameter) in parameters.enumerated() {
            folder.append(index == parameters.count - 1 ? parameter : parameter + ";")
        }
        return folder.text
    }
}
