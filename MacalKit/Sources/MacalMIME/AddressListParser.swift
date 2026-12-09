import Foundation
import MacalCore

/// RFC 5322 address-list parsing: mailboxes, groups (flattened to their members), quoted
/// and RFC 2047 encoded display names, comments, routes and obsolete forms.
public enum AddressListParser {
    /// Parses a raw (not RFC 2047 decoded) address header value.
    public static func parse(_ value: String) -> [EmailAddress] {
        var result: [EmailAddress] = []
        var current: [Token] = []
        for token in tokenize(value) {
            switch token {
            case .special(","):
                appendMailbox(current, to: &result)
                current = []
            case .special(":"):
                // Start of a group. The group's display name is dropped; its members follow.
                current = []
            case .special(";"):
                appendMailbox(current, to: &result)
                current = []
            default:
                current.append(token)
            }
        }
        appendMailbox(current, to: &result)
        return result
    }

    private enum Token {
        case word(String, quoted: Bool)
        case comment(String)
        case angle(String)
        case special(Unicode.Scalar)
    }

    private static func tokenize(_ value: String) -> [Token] {
        let scalars = Array(value.unicodeScalars)
        var tokens: [Token] = []
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            switch scalar {
            case " ", "\t", "\r", "\n", ">", ")":
                i += 1
            case "\"":
                i += 1
                var text = String.UnicodeScalarView()
                while i < scalars.count, scalars[i] != "\"" {
                    if scalars[i] == "\\", i + 1 < scalars.count { i += 1 }
                    text.append(scalars[i])
                    i += 1
                }
                i += 1
                tokens.append(.word(String(text), quoted: true))
            case "(":
                i += 1
                var depth = 1
                var text = String.UnicodeScalarView()
                while i < scalars.count {
                    let c = scalars[i]
                    if c == "\\", i + 1 < scalars.count {
                        text.append(scalars[i + 1])
                        i += 2
                        continue
                    }
                    if c == "(" { depth += 1 }
                    if c == ")" {
                        depth -= 1
                        if depth == 0 { i += 1; break }
                    }
                    text.append(c)
                    i += 1
                }
                tokens.append(.comment(String(text)))
            case "<":
                i += 1
                var text = String.UnicodeScalarView()
                var inQuotes = false
                while i < scalars.count {
                    let c = scalars[i]
                    if c == "\"" { inQuotes.toggle() }
                    if c == ">", !inQuotes { break }
                    text.append(c)
                    i += 1
                }
                i += 1
                tokens.append(.angle(String(text)))
            case ",", ":", ";", "@":
                tokens.append(.special(scalar))
                i += 1
            case "[":
                var text = String.UnicodeScalarView()
                while i < scalars.count {
                    text.append(scalars[i])
                    if scalars[i] == "]" { i += 1; break }
                    i += 1
                }
                tokens.append(.word(String(text), quoted: false))
            default:
                var text = String.UnicodeScalarView()
                while i < scalars.count, !isAtomTerminator(scalars[i]) {
                    text.append(scalars[i])
                    i += 1
                }
                tokens.append(.word(String(text), quoted: false))
            }
        }
        return tokens
    }

    private static func isAtomTerminator(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case " ", "\t", "\r", "\n", "\"", "(", ")", "<", ">", ",", ":", ";", "@", "[", "]": true
        default: false
        }
    }

    private static func appendMailbox(_ tokens: [Token], to result: inout [EmailAddress]) {
        guard !tokens.isEmpty else { return }

        if let angleIndex = tokens.firstIndex(where: { if case .angle = $0 { true } else { false } }),
           case .angle(let rawAddress) = tokens[angleIndex] {
            let address = cleanAddress(rawAddress)
            guard !address.isEmpty else { return }
            var name = phrase(tokens[..<angleIndex])
            if name.isEmpty { name = firstComment(tokens) }
            result.append(EmailAddress(name: name.isEmpty ? nil : name, address: address))
            return
        }

        var address = ""
        var wordCount = 0
        for token in tokens {
            switch token {
            case .word(let text, let quoted):
                address += quoted ? "\"\(text)\"" : text
                wordCount += 1
            case .special(let scalar):
                address.unicodeScalars.append(scalar)
            case .comment, .angle:
                break
            }
        }
        // A bare phrase with no address, e.g. "To: John Smith", carries no mailbox.
        guard !address.isEmpty, address.contains("@") || wordCount == 1 else { return }
        let name = firstComment(tokens)
        result.append(EmailAddress(name: name.isEmpty ? nil : name, address: address))
    }

    private static func phrase(_ tokens: ArraySlice<Token>) -> String {
        var text = ""
        var glue = false
        for token in tokens {
            switch token {
            case .word(let word, _):
                if !text.isEmpty, !glue { text += " " }
                text += word
                glue = false
            case .special(let scalar):
                // An unquoted address used as a name ("a@b.c <a@b.c>") stays together.
                text.unicodeScalars.append(scalar)
                glue = true
            case .comment, .angle:
                break
            }
        }
        return HeaderDecoding.decodeEncodedWords(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstComment(_ tokens: [Token]) -> String {
        for token in tokens {
            if case .comment(let text) = token {
                let decoded = HeaderDecoding.decodeEncodedWords(text).trimmingCharacters(in: .whitespacesAndNewlines)
                if !decoded.isEmpty { return decoded }
            }
        }
        return ""
    }

    private static func cleanAddress(_ raw: String) -> String {
        var address = stripComments(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        // Obsolete route: <@relay1,@relay2:user@example.com>
        if address.hasPrefix("@"), let colon = address.lastIndex(of: ":") {
            address = String(address[address.index(after: colon)...])
        }
        if address.lowercased().hasPrefix("mailto:") {
            address = String(address.dropFirst(7))
        }
        if !address.contains("\"") {
            address.removeAll { $0 == " " || $0 == "\t" }
        }
        return address
    }

    /// Removes (comments) outside quoted strings.
    private static func stripComments(_ value: String) -> String {
        guard value.contains("(") else { return value }
        var result = ""
        var depth = 0
        var inQuotes = false
        var escaped = false
        for character in value {
            if escaped {
                if depth == 0 { result.append(character) }
                escaped = false
            } else if character == "\\" {
                if depth == 0 { result.append(character) }
                escaped = true
            } else if character == "\"", depth == 0 {
                inQuotes.toggle()
                result.append(character)
            } else if character == "(", !inQuotes {
                depth += 1
            } else if character == ")", !inQuotes, depth > 0 {
                depth -= 1
            } else if depth == 0 {
                result.append(character)
            }
        }
        return result
    }
}
