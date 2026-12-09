import Foundation

enum BodyEncoder {
    /// Text with every CRLF or lone CR turned into LF.
    static func normalizeLineEndings(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Text that can go out as 7bit: printable ASCII and tabs, lines of at most 76 octets,
    /// no trailing whitespace (which transports may strip).
    static func is7BitSafe(_ text: String) -> Bool {
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let bytes = line.utf8
            if bytes.count > 76 { return false }
            if let last = bytes.last, last == 0x20 || last == 0x09 { return false }
            if bytes.contains(where: { ($0 < 0x20 && $0 != 0x09) || $0 > 0x7E }) { return false }
        }
        return true
    }

    /// (Content-Transfer-Encoding, encoded body with CRLF line endings) for UTF-8 text
    /// whose line endings are LF.
    static func encodeText(_ text: String) -> (encoding: String, body: String) {
        if is7BitSafe(text) {
            return ("7bit", text.replacingOccurrences(of: "\n", with: "\r\n"))
        }
        return ("quoted-printable", quotedPrintable(text))
    }

    /// RFC 2045 section 6.7 quoted-printable of the UTF-8 bytes. Hard line breaks become
    /// CRLF; encoded lines are at most 76 characters including the soft-break "=".
    static func quotedPrintable(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count + text.utf8.count / 8)
        var firstLine = true
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if !firstLine { output += "\r\n" }
            firstLine = false
            let bytes = Array(line.utf8)
            var length = 0
            for (index, byte) in bytes.enumerated() {
                let isLast = index == bytes.count - 1
                let token: String
                if byte == 0x20 || byte == 0x09 {
                    token = isLast ? Hex.escape(byte, prefix: "=") : String(Unicode.Scalar(byte))
                } else if byte >= 0x21, byte <= 0x7E, byte != 0x3D {
                    token = String(Unicode.Scalar(byte))
                } else {
                    token = Hex.escape(byte, prefix: "=")
                }
                // Room for the soft-break "=" unless this is the last token of the line.
                let limit = isLast ? 76 : 75
                if length + token.utf8.count > limit {
                    output += "=\r\n"
                    length = 0
                }
                output += token
                length += token.utf8.count
            }
        }
        return output
    }

    /// Base64 in 76-character CRLF-terminated lines.
    static func base64(_ data: Data) -> String {
        data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }
}

/// The minimal text/html alternative for a plain-text body.
enum PlainTextHTML {
    static let bodyStyle = "font-family: -apple-system, BlinkMacSystemFont, 'Helvetica Neue', Helvetica, Arial, sans-serif; font-size: 14px; line-height: 1.5;"
    static let quoteStyle = "margin: 0 0 0 0.8ex; padding-left: 1ex; border-left: 2px solid #ccc; color: #555;"

    /// `text` uses LF line endings.
    static func document(_ text: String) -> String {
        wrap(fragment(text))
    }

    /// The body content for `text` (LF line endings): paragraphs, links, "> " quotes.
    static func fragment(_ text: String) -> String {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return render(text.split(separator: "\n", omittingEmptySubsequences: false), detector: detector)
    }

    /// A minimal document around an HTML fragment, in the system font.
    static func wrap(_ fragment: String) -> String {
        let content = fragment.isEmpty || fragment.hasSuffix("\n") ? fragment : fragment + "\n"
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        </head>
        <body style="\(bodyStyle)">
        \(content)</body>
        </html>

        """
    }

    /// Escaped text with each line break as `<br>`.
    static func escapedLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { preserveSpaces(escape(String($0))) }
            .joined(separator: "<br>\n")
    }

    private static func render(_ lines: [Substring], detector: NSDataDetector?) -> String {
        var output = ""
        var paragraph: [Substring] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            output += "<p>" + paragraph.map { line(String($0), detector: detector) }.joined(separator: "<br>\n") + "</p>\n"
            paragraph = []
        }

        var index = 0
        while index < lines.count {
            let current = lines[index]
            if current.hasPrefix(">") {
                flush()
                var quoted: [Substring] = []
                while index < lines.count, lines[index].hasPrefix(">") {
                    var inner = lines[index].dropFirst()
                    if inner.hasPrefix(" ") { inner = inner.dropFirst() }
                    quoted.append(inner)
                    index += 1
                }
                output += "<blockquote type=\"cite\" style=\"\(quoteStyle)\">\n" + render(quoted, detector: detector) + "</blockquote>\n"
                continue
            }
            if current.allSatisfy({ $0 == " " || $0 == "\t" }) {
                flush()
            } else {
                paragraph.append(current)
            }
            index += 1
        }
        flush()
        return output
    }

    /// One line, escaped, with links made clickable and runs of spaces kept.
    private static func line(_ text: String, detector: NSDataDetector?) -> String {
        let nsText = text as NSString
        let matches = detector?.matches(in: text, range: NSRange(location: 0, length: nsText.length)) ?? []
        var output = ""
        var position = 0
        for match in matches {
            guard let url = match.url, let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme), match.range.location >= position
            else { continue }
            output += escape(nsText.substring(with: NSRange(location: position, length: match.range.location - position)))
            let label = nsText.substring(with: match.range)
            output += "<a href=\"\(escape(url.absoluteString))\">\(escape(label))</a>"
            position = match.range.location + match.range.length
        }
        output += escape(nsText.substring(from: position))
        return preserveSpaces(output)
    }

    static func escape(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        for character in text {
            switch character {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "\"": output += "&quot;"
            case "'": output += "&#39;"
            default: output.append(character)
            }
        }
        return output
    }

    /// Leading spaces, runs of spaces and tabs survive HTML whitespace collapsing.
    /// Only touches text outside tags; tags here never contain two spaces or a tab.
    private static func preserveSpaces(_ html: String) -> String {
        guard html.contains("  ") || html.hasPrefix(" ") || html.contains("\t") else { return html }
        var output = ""
        var previousWasSpace = true
        for character in html {
            if character == "\t" {
                output += "&nbsp;&nbsp;&nbsp;&nbsp;"
                previousWasSpace = true
            } else if character == " " {
                output += previousWasSpace ? "&nbsp;" : " "
                previousWasSpace = true
            } else {
                output.append(character)
                previousWasSpace = false
            }
        }
        return output
    }
}
