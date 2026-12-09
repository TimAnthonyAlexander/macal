import AppKit

/// Turns the compose editor's attributed text into what is sent: plain text for the
/// text/plain part and a clean HTML fragment for the text/html part.
///
/// HTML rules: only <p>, <br>, <b>, <i>, <u>, <ul>, <ol>, <li> and <a href>. Fonts, sizes and
/// colors from the editor are dropped. Lines separated by a single line break share a
/// paragraph (<br>); an empty line starts a new <p>; every further empty line adds an empty
/// paragraph. List paragraphs (`NSTextList`) become <ul>/<ol> with one <li> each, and their
/// "\t•\t" markers are removed. Links keep only http, https and mailto targets.
enum RichTextConverter {
    /// Formatting of one run of text.
    private struct Style: Equatable {
        var bold = false
        var italic = false
        var underline = false
        var link: String?
    }

    private enum ListKind: Equatable {
        case bulleted, numbered
    }

    private struct Paragraph {
        var runs: [(text: String, style: Style)]
        var list: ListKind?
        /// The list marker AppKit stored in the text ("•", "1."), for the plain-text version.
        var marker: String?
        var isEmpty: Bool { runs.allSatisfy { $0.text.isEmpty } }
        var markerPrefix: String { marker.map { "\($0) " } ?? "" }
    }

    // MARK: Plain text

    /// The text as typed, with list markers written as "• " / "1. " and link targets added
    /// in angle brackets when they differ from the linked text.
    static func plainText(_ text: NSAttributedString) -> String {
        paragraphs(of: text).map { paragraph in
            var line = ""
            for run in paragraph.runs {
                line += run.text
                if let link = run.style.link, plainLinkTarget(link) != run.text {
                    line += " <\(plainLinkTarget(link))>"
                }
            }
            return paragraph.markerPrefix + line
        }
        .joined(separator: "\n")
    }

    private static func plainLinkTarget(_ link: String) -> String {
        link.hasPrefix("mailto:") ? String(link.dropFirst("mailto:".count)) : link
    }

    // MARK: HTML

    static func html(_ text: NSAttributedString) -> String {
        var output = ""
        var openList: ListKind?
        var paragraphLines: [String] = []
        var pendingEmptyLines = 0

        func closeParagraph() {
            guard !paragraphLines.isEmpty else { return }
            output += "<p>" + paragraphLines.joined(separator: "<br>") + "</p>"
            paragraphLines = []
        }
        func closeList() {
            guard let list = openList else { return }
            output += list == .bulleted ? "</ul>" : "</ol>"
            openList = nil
        }

        for paragraph in paragraphs(of: text) {
            let inline = inlineHTML(paragraph.runs)
            if let list = paragraph.list {
                closeParagraph()
                pendingEmptyLines = 0
                if openList != list {
                    closeList()
                    output += list == .bulleted ? "<ul>" : "<ol>"
                    openList = list
                }
                output += "<li>" + (inline.isEmpty ? "<br>" : inline) + "</li>"
                continue
            }
            closeList()
            if paragraph.isEmpty {
                closeParagraph()
                pendingEmptyLines += 1
                continue
            }
            if pendingEmptyLines > 1 {
                output += String(repeating: "<p><br></p>", count: pendingEmptyLines - 1)
            }
            pendingEmptyLines = 0
            paragraphLines.append(inline)
        }
        closeParagraph()
        closeList()
        return output
    }

    private static func inlineHTML(_ runs: [(text: String, style: Style)]) -> String {
        var result = ""
        for run in runs where !run.text.isEmpty {
            var piece = escape(run.text)
            if run.style.underline { piece = "<u>\(piece)</u>" }
            if run.style.italic { piece = "<i>\(piece)</i>" }
            if run.style.bold { piece = "<b>\(piece)</b>" }
            if let link = run.style.link {
                piece = "<a href=\"\(escape(link))\">\(piece)</a>"
            }
            result += piece
        }
        return result
    }

    private static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "\t": result += " "
            default: result.append(character)
            }
        }
        return result
    }

    // MARK: Reading the attributed text

    private static func paragraphs(of text: NSAttributedString) -> [Paragraph] {
        let string = text.string as NSString
        var result: [Paragraph] = []
        var location = 0
        let length = string.length
        // Every line, including an empty last one after a trailing line break.
        while location <= length {
            var lineEnd = 0
            var contentsEnd = 0
            string.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            let range = NSRange(location: location, length: contentsEnd - location)
            result.append(paragraph(in: text, range: range))
            if lineEnd == contentsEnd { break }  // No line break after this line: it was the last.
            location = lineEnd
        }
        return result
    }

    private static func paragraph(in text: NSAttributedString, range: NSRange) -> Paragraph {
        var list: ListKind?
        var marker: String?
        var contentRange = range
        if range.location < text.length,
           let style = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle,
           let textList = style.textLists.last {
            list = textList.isNumbered ? .numbered : .bulleted
            let stripped = withoutMarker(range, in: text.string as NSString)
            let markerText = (text.string as NSString)
                .substring(with: NSRange(location: range.location, length: stripped.location - range.location))
                .trimmingCharacters(in: .whitespaces)
            marker = markerText.isEmpty ? (list == .bulleted ? "•" : nil) : markerText
            contentRange = stripped
        }
        var runs: [(text: String, style: Style)] = []
        text.enumerateAttributes(in: contentRange) { attributes, runRange, _ in
            let style = Self.style(of: attributes)
            let piece = (text.string as NSString).substring(with: runRange)
            if let last = runs.last, last.style == style {
                runs[runs.count - 1].text += piece
            } else {
                runs.append((piece, style))
            }
        }
        return Paragraph(runs: runs, list: list, marker: marker)
    }

    /// The paragraph without its leading "\t<marker>\t", as AppKit stores list markers in the text.
    private static func withoutMarker(_ range: NSRange, in string: NSString) -> NSRange {
        let line = string.substring(with: range)
        guard let match = line.prefixMatch(of: /\t[^\t]*\t/) else { return range }
        let markerLength = (String(match.output) as NSString).length
        return NSRange(location: range.location + markerLength, length: range.length - markerLength)
    }

    private static func style(of attributes: [NSAttributedString.Key: Any]) -> Style {
        var style = Style()
        if let font = attributes[.font] as? NSFont {
            let traits = font.fontDescriptor.symbolicTraits
            style.bold = traits.contains(.bold)
            style.italic = traits.contains(.italic)
        }
        if let underline = attributes[.underlineStyle] as? Int, underline != 0 {
            style.underline = true
        }
        if let link = attributes[.link] {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            if let url, let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                style.link = url.absoluteString
            }
        }
        // A link's underline comes from the link itself, not from the user's formatting.
        if style.link != nil { style.underline = false }
        return style
    }
}

extension NSTextList {
    /// True for numbered and lettered lists, false for bullet-style markers.
    var isNumbered: Bool {
        markerFormat != .disc && markerFormat != .circle && markerFormat != .square
            && markerFormat != .hyphen && markerFormat != .box && markerFormat != .check && markerFormat != .diamond
    }
}
