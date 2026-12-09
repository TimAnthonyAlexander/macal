import Foundation

/// Readable plain text from an HTML body, for quoting when a message has no text/plain part.
enum HTMLText {
    static func plainText(_ html: String) -> String {
        var text = html
        // Source line breaks are whitespace in HTML.
        text = text.replacing(#/\r\n|\r|\n|\t/#, with: " ")
        text = text.replacing(#/(?is)<!--.*?-->/#, with: "")
        text = text.replacing(#/(?is)<(head|script|style|title)\b[^>]*>.*?</\1\s*>/#, with: "")
        text = text.replacing(#/(?i)<br\b[^>]*>/#, with: "\n")
        text = text.replacing(#/(?i)</?(p|div|h[1-6]|li|tr|table|blockquote|pre|ul|ol|section|article|header|footer|hr)\b[^>]*>/#, with: "\n")
        text = text.replacing(#/(?i)</t[dh]\s*>/#, with: " ")
        text = text.replacing(#/<[^>]*>/#, with: "")
        text = decodeEntities(text)

        var lines: [String] = []
        var blankRun = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let collapsed = line.split(whereSeparator: { $0 == " " || $0 == "\u{00A0}" }).joined(separator: " ")
            if collapsed.isEmpty {
                blankRun += 1
                if blankRun > 1 || lines.isEmpty { continue }
            } else {
                blankRun = 0
            }
            lines.append(collapsed)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "ndash": "\u{2013}", "mdash": "\u{2014}", "hellip": "\u{2026}", "bull": "\u{2022}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "sbquo": "\u{201A}",
        "ldquo": "\u{201C}", "rdquo": "\u{201D}", "bdquo": "\u{201E}",
        "laquo": "\u{00AB}", "raquo": "\u{00BB}", "copy": "\u{00A9}", "reg": "\u{00AE}",
        "trade": "\u{2122}", "euro": "\u{20AC}", "pound": "\u{00A3}", "yen": "\u{00A5}",
        "cent": "\u{00A2}", "deg": "\u{00B0}", "middot": "\u{00B7}", "times": "\u{00D7}",
        "divide": "\u{00F7}", "sect": "\u{00A7}", "para": "\u{00B6}", "shy": "",
        "zwnj": "\u{200C}", "zwj": "\u{200D}", "ensp": " ", "emsp": " ", "thinsp": " ",
        "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß",
        "eacute": "é", "egrave": "è", "ecirc": "ê", "Eacute": "É", "aacute": "á", "agrave": "à",
        "acirc": "â", "iacute": "í", "oacute": "ó", "uacute": "ú", "ntilde": "ñ", "ccedil": "ç",
        "aring": "å", "oslash": "ø", "aelig": "æ", "Aring": "Å", "Oslash": "Ø", "AElig": "Æ",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard character == "&",
                  let semicolon = text[index...].prefix(12).firstIndex(of: ";")
            else {
                output.append(character)
                index = text.index(after: index)
                continue
            }
            let name = text[text.index(after: index)..<semicolon]
            if let decoded = decodeEntity(name) {
                output += decoded
                index = text.index(after: semicolon)
            } else {
                output.append(character)
                index = text.index(after: index)
            }
        }
        return output
    }

    private static func decodeEntity(_ name: Substring) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value: UInt32? = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16)
                : UInt32(digits, radix: 10)
            return value.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        }
        return named[String(name)]
    }
}
