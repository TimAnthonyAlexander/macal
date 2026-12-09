import Foundation

/// RFC 3676 format=flowed decoding. Lines ending in a space are joined with the next line
/// of the same quote depth; with DelSp=yes that trailing space is removed first.
/// Space-stuffing is undone and quoted paragraphs are written back as "> " prefixed lines.
enum FormatFlowed {
    static func decode(_ text: String, delSp: Bool) -> String {
        var output: [String] = []
        var paragraph = ""
        var paragraphDepth = 0
        var inParagraph = false

        func flush() {
            if paragraphDepth > 0 {
                let marks = String(repeating: ">", count: paragraphDepth)
                output.append(paragraph.isEmpty ? marks : "\(marks) \(paragraph)")
            } else {
                output.append(paragraph)
            }
            paragraph = ""
            inParagraph = false
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = rawLine
            var depth = 0
            while line.first == ">" {
                depth += 1
                line = line.dropFirst()
            }
            if line.first == " " { line = line.dropFirst() }

            if inParagraph, depth != paragraphDepth { flush() }

            let isSignatureSeparator = line == "-- "
            let isFlowed = !isSignatureSeparator && line.last == " "
            var content = line
            if isFlowed, delSp { content = content.dropLast() }

            if !inParagraph {
                paragraphDepth = depth
                inParagraph = true
            }
            paragraph += content
            if !isFlowed { flush() }
        }
        if inParagraph { flush() }
        return output.joined(separator: "\n")
    }
}
