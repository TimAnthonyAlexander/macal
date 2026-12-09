import Foundation

/// Makes dates and times in an HTML body clickable: each one found in the text between tags is
/// wrapped in `<a href="x-macal-date:…">`. Tags, attributes, comments and the content of
/// existing links, `<head>`, `<style>`, `<script>`, `<title>`, `<textarea>`, form controls and
/// `<svg>` are copied unchanged, so links, quotes and sanitized markup keep their structure.
public enum HTMLDateLinker {
    /// Elements whose text is never linked.
    static let skippedElements: Set<String> = [
        "a", "head", "title", "style", "script", "textarea", "select", "option", "button", "svg", "noscript",
    ]
    /// Elements whose content is raw text up to their closing tag; copied without scanning.
    static let rawTextElements: Set<String> = ["style", "script", "textarea", "title", "xmp", "noscript"]

    public static func link(_ html: String) -> String {
        let bytes = Array(html.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + bytes.count / 16)
        var skipDepth: [String: Int] = [:]
        var textStart = 0
        var index = 0

        func flushText(upTo end: Int) {
            guard textStart < end else { return }
            let segment = bytes[textStart..<end]
            if skipDepth.values.allSatisfy({ $0 == 0 }) {
                output += linkText(segment)
            } else {
                output += segment
            }
        }

        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<"), index + 1 < bytes.count else {
                index += 1
                continue
            }
            let next = bytes[index + 1]
            if next == UInt8(ascii: "!") || next == UInt8(ascii: "?") {
                flushText(upTo: index)
                let end = endOfDeclaration(bytes, from: index)
                output += bytes[index..<end]
                index = end
                textStart = end
            } else if next == UInt8(ascii: "/"), index + 2 < bytes.count, isLetter(bytes[index + 2]) {
                flushText(upTo: index)
                let (name, afterName) = scanName(bytes, from: index + 2)
                let end = endOfTag(bytes, from: afterName)
                output += bytes[index..<end]
                if let depth = skipDepth[name], depth > 0 { skipDepth[name] = depth - 1 }
                index = end
                textStart = end
            } else if isLetter(next) {
                flushText(upTo: index)
                let (name, afterName) = scanName(bytes, from: index + 1)
                var end = endOfTag(bytes, from: afterName)
                let selfClosing = end >= 2 && bytes[end - 2] == UInt8(ascii: "/")
                if rawTextElements.contains(name), !selfClosing {
                    end = endOfElement(name, bytes, from: end)
                } else if skippedElements.contains(name), !selfClosing {
                    skipDepth[name, default: 0] += 1
                } else if name == "body" {
                    // The body ends a head that was never closed, as in a browser.
                    skipDepth["head"] = 0
                }
                output += bytes[index..<end]
                index = end
                textStart = end
            } else {
                index += 1
            }
        }
        flushText(upTo: bytes.count)
        return String(decoding: output, as: UTF8.self)
    }

    /// One run of text (raw HTML, entities undecoded) with its dates wrapped in links. Dates are
    /// detected on the decoded text; link boundaries always fall between characters or entities.
    static func linkText(_ raw: ArraySlice<UInt8>) -> [UInt8] {
        guard raw.contains(where: { $0 >= 0x30 && $0 <= 0x39 }) || raw.contains(where: isLetter) else {
            return Array(raw)
        }
        let (decoded, offsets) = decode(raw)
        let dates = DateDetection.dates(in: decoded)
        guard !dates.isEmpty else { return Array(raw) }
        var output: [UInt8] = []
        var position = raw.startIndex
        for date in dates {
            let start = offsets[date.range.location]
            let end = offsets[date.range.location + date.range.length]
            guard start >= position, end > start else { continue }
            output += raw[position..<start]
            output += Array("<a href=\"\(date.link.url.absoluteString)\">".utf8)
            output += raw[start..<end]
            output += Array("</a>".utf8)
            position = end
        }
        output += raw[position...]
        return output
    }

    /// The text with entities decoded, and for each UTF-16 unit of it the index in `raw` where
    /// its character or entity starts (plus one final entry: the end of `raw`).
    static func decode(_ raw: ArraySlice<UInt8>) -> (String, [Int]) {
        var units: [UInt16] = []
        var offsets: [Int] = []
        units.reserveCapacity(raw.count)
        offsets.reserveCapacity(raw.count + 1)
        var index = raw.startIndex
        func append(_ scalar: Unicode.Scalar, at offset: Int) {
            for unit in String(Character(scalar)).utf16 {
                units.append(unit)
                offsets.append(offset)
            }
        }
        while index < raw.endIndex {
            let byte = raw[index]
            if byte == UInt8(ascii: "&"), let (scalar, length) = entity(raw, at: index) {
                append(scalar, at: index)
                index += length
                continue
            }
            let length = byte < 0x80 ? 1 : byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            let end = min(index + length, raw.endIndex)
            let text = String(decoding: raw[index..<end], as: UTF8.self)
            for unit in text.utf16 {
                units.append(unit)
                offsets.append(index)
            }
            index = end
        }
        offsets.append(raw.endIndex)
        return (String(decoding: units, as: UTF16.self), offsets)
    }

    private static let namedEntities: [String: Unicode.Scalar] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "ndash": "\u{2013}", "mdash": "\u{2014}", "thinsp": " ", "ensp": " ", "emsp": " ",
    ]

    /// The character an entity at `index` stands for and the entity's length in bytes.
    static func entity(_ raw: ArraySlice<UInt8>, at index: Int) -> (Unicode.Scalar, Int)? {
        var end = index + 1
        while end < raw.endIndex, end - index <= 10, raw[end] != UInt8(ascii: ";") { end += 1 }
        guard end < raw.endIndex, raw[end] == UInt8(ascii: ";") else { return nil }
        let name = String(decoding: raw[(index + 1)..<end], as: UTF8.self)
        let length = end - index + 1
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            guard let value, let scalar = Unicode.Scalar(value), value != 0 else { return nil }
            return (scalar == "\u{00A0}" ? " " : scalar, length)
        }
        return namedEntities[name.lowercased()].map { ($0, length) }
    }

    // MARK: Scanning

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

    /// Index past the closing tag of `name`, or the end of the input.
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

    /// Past `<!-- … -->`, `<![CDATA[ … ]]>`, `<!DOCTYPE …>` or `<? … >`.
    static func endOfDeclaration(_ bytes: [UInt8], from start: Int) -> Int {
        func hasPrefix(_ text: String, at index: Int) -> Bool {
            let needle = Array(text.utf8)
            return index + needle.count <= bytes.count && Array(bytes[index..<index + needle.count]) == needle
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
        isLetter(byte) || (byte >= 0x30 && byte <= 0x39) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ":")
            || byte == UInt8(ascii: "_")
    }

    static func lower(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }
}
