import Foundation
import MacalCore

/// The text of a message for the search index.
public enum SearchableText {
    /// The plain-text body, or the HTML body as text when there is no plain text. Empty for a
    /// message without either.
    public static func body(of content: MessageContent) -> String {
        if let plain = content.plainText, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return plain
        }
        if let html = content.html { return HTMLText.plainText(html) }
        return ""
    }

    /// `body(of:)` of a raw RFC 5322 message; empty if it cannot be parsed.
    public static func body(ofRaw raw: Data) -> String {
        guard let parsed = try? MIMEParser.parse(raw) else { return "" }
        return body(of: parsed.content)
    }
}
