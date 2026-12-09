import Foundation

/// Makes a received HTML body safe to embed in an outgoing message (the quote of a reply or
/// the body of a forward).
///
/// Removed: `<script>`, `<iframe>`, `<object>`, `<embed>`, `<frame>`, `<frameset>`, `<applet>`
/// with their content; `<form>`, `<link>`, `<meta>`, `<base>` tags (a form's content stays);
/// comments, doctypes and processing instructions; every `on*` event attribute, `srcdoc`, and
/// URL attributes whose value is a `javascript:`, `vbscript:` or `data:text/html` URL (also when
/// obfuscated with entities, whitespace or control characters); `style` attributes containing
/// `expression(` or `javascript:`. Inline styles, images and `<style>` blocks are kept.
///
/// The parser is a tolerant tag scanner, not a DOM: text between tags is copied as it is,
/// tags are rebuilt from their parsed name and attributes, so a malformed tag cannot smuggle
/// an attribute past the filter.
public enum HTMLSanitizer {
    /// Removed together with everything up to their closing tag.
    static let droppedWithContent: Set<String> = [
        "script", "iframe", "object", "frameset", "applet", "noembed",
    ]
    /// Removed, opening and closing tag; their content stays. `embed` and `frame` are void
    /// elements, so dropping the tag drops all of them.
    static let droppedTags: Set<String> = ["form", "link", "meta", "base", "embed", "frame"]
    /// Attributes holding a URL that a browser may load or navigate to.
    static let urlAttributes: Set<String> = [
        "href", "src", "action", "formaction", "background", "lowsrc", "dynsrc", "poster",
        "data", "codebase", "cite", "longdesc", "usemap", "xlink:href", "srcset", "ping",
    ]

    public static func sanitize(_ html: String) -> String {
        let bytes = Array(html.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "<") else {
                output.append(byte)
                index += 1
                continue
            }
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            if next == UInt8(ascii: "!") || next == UInt8(ascii: "?") {
                index = skipMarkupDeclaration(bytes, from: index)
                continue
            }
            if next == UInt8(ascii: "/"), index + 2 < bytes.count, isLetter(bytes[index + 2]) {
                let (name, end) = scanName(bytes, from: index + 2)
                let close = endOfTag(bytes, from: end)
                if !droppedWithContent.contains(name) && !droppedTags.contains(name) {
                    output += Array("</\(name)>".utf8)
                }
                index = close
                continue
            }
            guard isLetter(next) else {
                // A "<" that starts no tag is text.
                output += Array("&lt;".utf8)
                index += 1
                continue
            }
            let tag = scanTag(bytes, from: index + 1)
            if droppedWithContent.contains(tag.name) {
                index = tag.selfClosing ? tag.end : endOfElement(tag.name, bytes, from: tag.end)
                continue
            }
            if !droppedTags.contains(tag.name) {
                output += Array(render(tag).utf8)
            }
            index = tag.end
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// The sanitized HTML reduced to what can sit inside another document's body: the
    /// content of `<body>` (or the whole input when it has none, minus `<html>`, `<head>`
    /// and `<body>` tags), preceded by any `<style>` blocks of the head.
    public static func embeddable(_ html: String) -> String {
        let clean = sanitize(html)
        let styleBlock = #/(?is)<style\b[^>]*>.*?</style>/#
        var head = ""
        var body = clean
        if let open = clean.firstMatch(of: #/(?i)<body\b[^>]*>/#) {
            head = String(clean[..<open.range.lowerBound])
            var inner = clean[open.range.upperBound...]
            if let close = inner.ranges(of: #/(?i)</body>/#).last {
                inner = inner[..<close.lowerBound]
            }
            body = String(inner)
        } else if let headMatch = clean.firstMatch(of: #/(?is)<head\b[^>]*>.*?</head>/#) {
            head = String(clean[headMatch.range])
            body = String(clean[..<headMatch.range.lowerBound] + clean[headMatch.range.upperBound...])
        }
        let styles = head.matches(of: styleBlock).map { String($0.output) }.joined(separator: "\n")
        body = body.replacing(#/(?i)</?(html|head|body)\b[^>]*>/#, with: "")
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return styles.isEmpty ? body : styles + "\n" + body
    }

    // MARK: - Tags

    struct Tag {
        var name: String
        var attributes: [(name: String, value: String?, quote: UInt8)]
        var selfClosing: Bool
        /// Index just past the closing ">".
        var end: Int
    }

    /// Parses a start tag whose name begins at `start` (just past "<").
    static func scanTag(_ bytes: [UInt8], from start: Int) -> Tag {
        let (name, afterName) = scanName(bytes, from: start)
        var tag = Tag(name: name, attributes: [], selfClosing: false, end: bytes.count)
        var index = afterName
        while index < bytes.count {
            let byte = bytes[index]
            if isSpace(byte) {
                index += 1
            } else if byte == UInt8(ascii: ">") {
                tag.end = index + 1
                return tag
            } else if byte == UInt8(ascii: "/") {
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: ">") {
                    tag.selfClosing = true
                    tag.end = index + 2
                    return tag
                }
                index += 1
            } else {
                // Attribute name: up to whitespace, "=", ">" or "/".
                let nameStart = index
                while index < bytes.count, !isSpace(bytes[index]),
                      bytes[index] != UInt8(ascii: "="), bytes[index] != UInt8(ascii: ">"),
                      bytes[index] != UInt8(ascii: "/") || index == nameStart {
                    index += 1
                }
                let attributeName = String(decoding: bytes[nameStart..<index], as: UTF8.self).lowercased()
                var lookahead = index
                while lookahead < bytes.count, isSpace(bytes[lookahead]) { lookahead += 1 }
                guard lookahead < bytes.count, bytes[lookahead] == UInt8(ascii: "=") else {
                    tag.attributes.append((attributeName, nil, 0))
                    continue
                }
                index = lookahead + 1
                while index < bytes.count, isSpace(bytes[index]) { index += 1 }
                guard index < bytes.count else { break }
                let quote = bytes[index]
                if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                    let valueStart = index + 1
                    var valueEnd = valueStart
                    while valueEnd < bytes.count, bytes[valueEnd] != quote { valueEnd += 1 }
                    let value = String(decoding: bytes[valueStart..<valueEnd], as: UTF8.self)
                    tag.attributes.append((attributeName, value, quote))
                    index = min(valueEnd + 1, bytes.count)
                } else {
                    let valueStart = index
                    while index < bytes.count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: ">") { index += 1 }
                    let value = String(decoding: bytes[valueStart..<index], as: UTF8.self)
                    tag.attributes.append((attributeName, value, UInt8(ascii: "\"")))
                }
            }
        }
        return tag
    }

    static func render(_ tag: Tag) -> String {
        var output = "<" + tag.name
        for attribute in tag.attributes where isAllowed(attribute.name, value: attribute.value) {
            guard !attribute.name.isEmpty, attribute.name.allSatisfy(isAttributeNameCharacter) else { continue }
            output += " " + attribute.name
            guard let value = attribute.value else { continue }
            if attribute.quote == UInt8(ascii: "'") {
                output += "='" + value + "'"
            } else {
                output += "=\"" + value.replacingOccurrences(of: "\"", with: "&quot;") + "\""
            }
        }
        return output + (tag.selfClosing ? " />" : ">")
    }

    static func isAllowed(_ name: String, value: String?) -> Bool {
        if name.hasPrefix("on") || name == "srcdoc" || name == "formaction" { return false }
        guard let value else { return true }
        if urlAttributes.contains(name) {
            let normalized = normalizedURL(value)
            for scheme in ["javascript:", "vbscript:", "data:text/html", "livescript:"] where normalized.contains(scheme) {
                if name == "srcset" || normalized.hasPrefix(scheme) { return false }
            }
        }
        if name == "style" {
            let normalized = normalizedURL(value)
            if normalized.contains("expression(") || normalized.contains("javascript:") || normalized.contains("-moz-binding") {
                return false
            }
        }
        return true
    }

    /// The value with entities decoded, ASCII whitespace and control characters removed and
    /// letters lowercased, as a browser reads a URL scheme.
    static func normalizedURL(_ value: String) -> String {
        // Browsers accept numeric references without the ";" and the HTML5 names below.
        var decoded = value.replacing(#/&#([xX][0-9a-fA-F]{1,6}|[0-9]{1,7});?/#) { match -> String in
            let digits = match.output.1
            let scalar = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            return scalar.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? ""
        }
        decoded = decoded.replacing(#/(?i)&(colon|tab|newline);/#) { match -> String in
            switch match.output.1.lowercased() {
            case "colon": ":"
            default: " "
            }
        }
        return HTMLText.decodeEntities(decoded).unicodeScalars
            .filter { $0.value > 0x20 && $0.value != 0x7F }
            .map { String($0) }.joined().lowercased()
    }

    // MARK: - Scanning

    static func scanName(_ bytes: [UInt8], from start: Int) -> (String, Int) {
        var index = start
        while index < bytes.count, isNameCharacter(bytes[index]) { index += 1 }
        return (String(decoding: bytes[start..<index], as: UTF8.self).lowercased(), index)
    }

    /// Index past the ">" that ends the tag, honoring quoted attribute values.
    static func endOfTag(_ bytes: [UInt8], from start: Int) -> Int {
        var index = start
        var quote: UInt8 = 0
        while index < bytes.count {
            let byte = bytes[index]
            if quote != 0 {
                if byte == quote { quote = 0 }
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
            } else if byte == UInt8(ascii: ">") {
                return index + 1
            }
            index += 1
        }
        return bytes.count
    }

    /// Index past the closing tag of `name`, or the end of the input when it never closes
    /// (an unclosed script swallows the rest, as a browser would treat it).
    static func endOfElement(_ name: String, _ bytes: [UInt8], from start: Int) -> Int {
        let needle = Array("</\(name)".utf8)
        var index = start
        while index + needle.count <= bytes.count {
            if bytes[index] == UInt8(ascii: "<") {
                var matches = true
                for offset in 1..<needle.count where lower(bytes[index + offset]) != needle[offset] {
                    matches = false
                    break
                }
                let after = index + needle.count
                if matches, after == bytes.count || !isNameCharacter(bytes[after]) {
                    return endOfTag(bytes, from: after)
                }
            }
            index += 1
        }
        return bytes.count
    }

    /// Skips `<!-- ... -->`, `<!DOCTYPE ...>`, `<![CDATA[ ... ]]>` and `<? ... >`.
    static func skipMarkupDeclaration(_ bytes: [UInt8], from start: Int) -> Int {
        func hasPrefix(_ text: String, at index: Int) -> Bool {
            let needle = Array(text.utf8)
            guard index + needle.count <= bytes.count else { return false }
            return Array(bytes[index..<index + needle.count]) == needle
        }
        func find(_ text: String, from index: Int) -> Int {
            let needle = Array(text.utf8)
            var position = index
            while position + needle.count <= bytes.count {
                if Array(bytes[position..<position + needle.count]) == needle { return position + needle.count }
                position += 1
            }
            return bytes.count
        }
        if hasPrefix("<!--", at: start) { return find("-->", from: start + 4) }
        if hasPrefix("<![CDATA[", at: start) { return find("]]>", from: start + 9) }
        return endOfTag(bytes, from: start + 2)
    }

    static func isLetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    static func isNameCharacter(_ byte: UInt8) -> Bool {
        isLetter(byte) || (byte >= 0x30 && byte <= 0x39) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ":") || byte == UInt8(ascii: "_")
    }

    static func isAttributeNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "-_:.".contains(character))
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
    }

    static func lower(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }
}
