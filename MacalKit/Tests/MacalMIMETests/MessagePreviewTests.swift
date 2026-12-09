import Foundation
import MacalCore
import Testing
@testable import MacalMIME

struct MessagePreviewTests {
    private func preview(
        _ bytes: Data, encoding: String? = nil, charset: String? = "utf-8", html: Bool = false, truncated: Bool = true
    ) -> String {
        MessagePreview.preview(partial: bytes, transferEncoding: encoding, charset: charset, isHTML: html, isTruncated: truncated)
    }

    // MARK: - Truncated parts

    @Test func truncatedBase64DropsTheIncompleteGroupAndCharacter() {
        let text = "Grüße aus Münster, schöne Grüße zurück. "
        let encoded = Data(String(repeating: text, count: 5).utf8).base64EncodedString(options: .lineLength76Characters)
        // Every cut point: mid-group, mid-line-break, mid-character.
        for cut in stride(from: 40, to: 200, by: 1) {
            let result = preview(Data(encoded.utf8.prefix(cut)), encoding: "BASE64")
            #expect(!result.contains("\u{FFFD}"), "cut at \(cut): \(result)")
            #expect(String(repeating: text, count: 5).hasPrefix(result), "cut at \(cut): \(result)")
        }
    }

    @Test func untruncatedBase64DecodesWhole() {
        let encoded = Data("Hello there".utf8).base64EncodedString()
        #expect(preview(Data(encoded.utf8), encoding: "base64", truncated: false) == "Hello there")
    }

    @Test func truncatedQuotedPrintableDropsAHalfEscape() {
        let body = "Caf=C3=A9 au lait =E2=80=94 tr=C3=A8s bien"
        #expect(preview(Data(body.prefix(26).utf8), encoding: "QUOTED-PRINTABLE") == "Café au lait")
        #expect(preview(Data(body.prefix(25).utf8), encoding: "QUOTED-PRINTABLE") == "Café au lait")
        #expect(preview(Data(body.prefix(19).utf8), encoding: "QUOTED-PRINTABLE") == "Café au lait")
        #expect(preview(Data(body.utf8), encoding: "QUOTED-PRINTABLE", truncated: false) == "Café au lait — très bien")
        // A soft line break cut after its "=".
        #expect(preview(Data("Hello wor=".utf8), encoding: "quoted-printable") == "Hello wor")
    }

    @Test func truncatedUTF8DropsThePartialCharacter() {
        let bytes = Array("Hallo Jürgen 👋".utf8)
        #expect(preview(Data(bytes.prefix(8))) == "Hallo J")
        #expect(preview(Data(bytes.prefix(bytes.count - 1))) == "Hallo Jürgen")
        #expect(preview(Data(bytes.prefix(bytes.count - 3)), charset: nil) == "Hallo Jürgen")
        #expect(preview(Data(bytes)) == "Hallo Jürgen 👋")
    }

    @Test func latin1AndShiftJIS() {
        // "Grüße aus Köln" in ISO-8859-1.
        let latin: [UInt8] = [0x47, 0x72, 0xFC, 0xDF, 0x65, 0x20, 0x61, 0x75, 0x73, 0x20, 0x4B, 0xF6, 0x6C, 0x6E]
        #expect(preview(Data(latin), charset: "ISO-8859-1") == "Grüße aus Köln")
        #expect(preview(Data(latin), charset: "\"iso-8859-1\"", truncated: false) == "Grüße aus Köln")

        let japanese = "日本語のテキスト"
        let sjis = Array(japanese.data(using: .shiftJIS)!)
        // Cut in the middle of the third character (two bytes each).
        #expect(preview(Data(sjis.prefix(5)), charset: "Shift_JIS") == "日本")
        #expect(preview(Data(sjis), charset: "shift_jis", truncated: false) == japanese)
    }

    @Test func truncatedHTMLDropsHeadStyleAndHalfTags() {
        let html = """
            <html><head><title>Newsletter</title><style>body { color: red; }</style></head>
            <body><p>Hello&nbsp;there,</p><p>Second &amp; third</p><div style="color:
            """
        #expect(preview(Data(html.utf8), html: true) == "Hello there, Second & third")

        // Cut inside the head: nothing readable yet.
        #expect(preview(Data("<html><head><style>.a { color: red; } .b {".utf8), html: true) == "")
        #expect(preview(Data("<p>Hi</p><style>.a{".utf8), html: true) == "Hi")
        #expect(preview(Data("<p>Hi</p><!-- a comment".utf8), html: true) == "Hi")
        #expect(preview(Data("<p>Fish &am".utf8), html: true) == "Fish")
        #expect(preview(Data("<p>Fish &#82".utf8), html: true) == "Fish")
        #expect(preview(Data("<header>Top</header><p>Text</p>".utf8), html: true, truncated: false) == "Top Text")
        #expect(preview(Data("<p>Uno</p><script>var a = '<p>no</p>';".utf8), html: true) == "Uno")
    }

    @Test func htmlInBase64() {
        let html = "<div>Ihre Bestellung &#252;ber 3 Artikel</div><div>wurde versandt.</div>"
        let encoded = Data(html.utf8).base64EncodedString(options: .lineLength76Characters)
        #expect(preview(Data(encoded.utf8), encoding: "BASE64", html: true, truncated: false)
            == "Ihre Bestellung über 3 Artikel wurde versandt.")
    }

    // MARK: - Cleanup

    @Test func quotedRepliesAndAttributionsAreDropped() {
        let reply = """
            Sounds good, see you then.

            On Mon, Dec 7, 2026 at 10:00 AM Tim <tim@example.test> wrote:
            > Lunch tomorrow?
            > 12:30?
            """
        #expect(MessagePreview.preview(fromText: reply) == "Sounds good, see you then.")

        let wrapped = """
            Yes.
            On Mon, Dec 7, 2026 at 10:00 AM Someone With A Long Name <
            someone@example.test> wrote:
            Quoted without markers
            """
        #expect(MessagePreview.preview(fromText: wrapped) == "Yes.")

        let german = "Passt!\n\nAm 07.12.2026 um 10:00 schrieb Tim <tim@example.test>:\n> Morgen?"
        #expect(MessagePreview.preview(fromText: german) == "Passt!")

        let inline = "> first quote\nMy answer\n> second quote\nMore"
        #expect(MessagePreview.preview(fromText: inline) == "My answer More")

        let outlook = "Done.\n\nFrom: Tim <tim@example.test>\nSent: Monday\nSubject: Task"
        #expect(MessagePreview.preview(fromText: outlook) == "Done.")
        let original = "Done.\n-----Original Message-----\nFrom: x"
        #expect(MessagePreview.preview(fromText: original) == "Done.")
        let signature = "Thanks\n-- \nTim\nSent from my phone"
        #expect(MessagePreview.preview(fromText: signature) == "Thanks")
    }

    @Test func whitespaceAndInvisibleCharactersCollapse() {
        let text = "  Hello\u{00A0}\u{00A0}world\t\n\n\u{200B}\u{034F} \u{00AD}again\r\n  "
        #expect(MessagePreview.preview(fromText: text) == "Hello world again")
        // Emoji sequences keep their joiners.
        #expect(MessagePreview.preview(fromText: "Family 👨‍👩‍👧") == "Family 👨‍👩‍👧")
    }

    @Test func longTextIsCutOnAWordBoundary() {
        let words = (1...80).map { "word\($0)" }.joined(separator: " ")
        let result = MessagePreview.preview(fromText: words)
        #expect(result.count <= MessagePreview.maximumLength)
        #expect(result.count > MessagePreview.maximumLength * 3 / 4)
        #expect(words.hasPrefix(result + " "))

        // One endless word is cut mid-word.
        let long = String(repeating: "x", count: 500)
        #expect(MessagePreview.preview(fromText: long).count == MessagePreview.maximumLength)
    }

    @Test func previewOfContentPrefersPlainTextThenHTML() {
        let both = MessageContent(plainText: "Plain body", html: "<p>HTML body</p>", attachments: [])
        #expect(MessagePreview.preview(of: both) == "Plain body")
        let blankPlain = MessageContent(plainText: " \n ", html: "<p>HTML body</p>", attachments: [])
        #expect(MessagePreview.preview(of: blankPlain) == "HTML body")
        #expect(MessagePreview.preview(of: MessageContent(plainText: nil, html: nil, attachments: [])) == "")
    }
}
