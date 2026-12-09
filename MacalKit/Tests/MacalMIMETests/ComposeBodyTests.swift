import Foundation
import MacalCore
@testable import MacalMIME
import Testing

/// `htmlBody` and `quoted` in `MessageBuilder`, round-tripped through `MIMEParser`.
@Suite struct ComposeBodyTests {
    static let anna = EmailAddress(name: "Anna Example", address: "anna@example.org")
    static let ben = EmailAddress(name: "Ben Sample", address: "ben@example.com")

    func roundTrip(_ message: OutgoingMessage) throws -> MessageContent {
        try MIMEParser.parse(try MessageBuilder.build(message, messageIDDomain: "macal.test").raw).content
    }

    func message(body: String, htmlBody: String? = nil, quoted: QuotedOriginal? = nil) -> OutgoingMessage {
        OutgoingMessage(from: Self.anna, to: [Self.ben], subject: "Hi", body: body, htmlBody: htmlBody, quoted: quoted)
    }

    @Test func htmlBodyIsTheHTMLPart() throws {
        let content = try roundTrip(message(body: "Hello bold world", htmlBody: "<p>Hello <b>bold</b> world</p>"))
        #expect(content.plainText == "Hello bold world")
        let html = try #require(content.html)
        #expect(html.hasPrefix("<!DOCTYPE html>"))
        #expect(html.contains("-apple-system"))
        #expect(html.contains("<p>Hello <b>bold</b> world</p>\n</body>"))
    }

    @Test func withoutHTMLBodyOrQuoteTheDerivedDocumentIsUnchanged() throws {
        let body = "Line one\n\nLine two"
        let content = try roundTrip(message(body: body))
        #expect(content.html == PlainTextHTML.document(body))
    }

    @Test func replyQuoteFromText() throws {
        let quoted = QuotedOriginal(
            attribution: "On Dec 8, 2026 at 2:05 PM, Ben <b> wrote:",
            text: "First\n\n> older\nLast <tag> & co\n\n",
            html: nil, isForward: false
        )
        let content = try roundTrip(message(body: "My answer\n\n-- \nAnna\n", quoted: quoted))
        #expect(content.plainText == """
        My answer

        -- \nAnna

        On Dec 8, 2026 at 2:05 PM, Ben <b> wrote:
        > First
        >
        >> older
        > Last <tag> & co

        """)
        let html = try #require(content.html)
        #expect(html.contains("<p>My answer</p>"))
        #expect(html.contains("<div>On Dec 8, 2026 at 2:05 PM, Ben &lt;b&gt; wrote:</div>"))
        #expect(html.contains("<blockquote type=\"cite\" style=\"margin:0 0 0 .8ex;border-left:2px solid #c8c8c8;padding-left:1ex\">"))
        #expect(html.contains("First<br>\n<br>\n&gt; older<br>\nLast &lt;tag&gt; &amp; co\n</blockquote>"))
        // The user's text comes before the quote.
        let answer = try #require(html.range(of: "My answer"))
        let quote = try #require(html.range(of: "<blockquote"))
        #expect(answer.upperBound < quote.lowerBound)
    }

    @Test func replyQuoteFromHTMLIsSanitized() throws {
        let original = """
        <html><head><meta http-equiv="refresh" content="0;url=https://evil.example"><style>.x { color: red; }</style>
        <link rel="stylesheet" href="https://evil.example/a.css"><base href="https://evil.example/"></head>
        <body onload="steal()"><div class="x" style="font-size: 13px">Styled <img src="https://img.example/a.png" width="10" onerror="steal()"></div>
        <script>steal()</script><iframe src="https://evil.example"></iframe><form action="https://evil.example"><input name="q"></form>
        <a href="javascript:steal()">bad link</a> <a href="https://ok.example">good link</a></body></html>
        """
        let quoted = QuotedOriginal(attribution: "Ben wrote:", text: "Styled", html: original, isForward: false)
        let content = try roundTrip(message(body: "", htmlBody: "<p>Reply</p>", quoted: quoted))
        let html = try #require(content.html)
        #expect(html.contains("<style>.x { color: red; }</style>"))
        #expect(html.contains("<div class=\"x\" style=\"font-size: 13px\">Styled <img src=\"https://img.example/a.png\" width=\"10\">"))
        #expect(html.contains("<a href=\"https://ok.example\">good link</a>"))
        #expect(html.contains("<a>bad link</a>"))
        #expect(html.contains("<input name=\"q\">"))
        for banned in ["steal()", "evil.example", "<script", "<iframe", "<form", "<meta http", "<link", "<base", "onload", "onerror"] {
            #expect(!html.contains(banned), "\(banned)")
        }
        #expect(content.plainText == "Ben wrote:\n> Styled\n")
    }

    @Test func forwardUsesDivAndUnprefixedText() throws {
        let quoted = QuotedOriginal(
            attribution: "Begin forwarded message:\n\nFrom: Ben <ben@example.com>\nSubject: Plan",
            text: "Original\ntext",
            html: "<p>Original<br>text</p>", isForward: true
        )
        let content = try roundTrip(message(body: "FYI", quoted: quoted))
        #expect(content.plainText == "FYI\n\nBegin forwarded message:\n\nFrom: Ben <ben@example.com>\nSubject: Plan\n\nOriginal\ntext\n")
        let html = try #require(content.html)
        #expect(!html.contains("<blockquote"))
        #expect(html.contains("<div>Begin forwarded message:<br>\n<br>\nFrom: Ben &lt;ben@example.com&gt;<br>\nSubject: Plan</div>"))
        #expect(html.contains("<div>\n<p>Original<br>text</p>\n</div>"))
    }

    @Test func emptyBodyStartsWithTheQuote() throws {
        let quoted = QuotedOriginal(attribution: "Ben wrote:", text: "Hi", html: nil, isForward: false)
        #expect(try roundTrip(message(body: "", quoted: quoted)).plainText == "Ben wrote:\n> Hi\n")
    }
}

@Suite struct HTMLSanitizerTests {
    @Test(arguments: [
        ("<p>a</p><script>alert(1)</script><p>b</p>", "<p>a</p><p>b</p>"),
        ("<SCRIPT type=\"text/javascript\">x()</SCRIPT >ok", "ok"),
        ("<script/src=\"x.js\"></script>ok", "ok"),
        ("before<script>never closed", "before"),
        ("<iframe src=\"https://x\">fallback</iframe>ok", "ok"),
        ("<object data=\"x.swf\"><param name=\"a\"></object>ok", "ok"),
        ("<embed src=\"x.swf\">ok", "ok"),
        ("<form action=\"/x\"><input name=\"a\"></form>", "<input name=\"a\">"),
        ("<link rel=\"stylesheet\" href=\"x.css\"><meta charset=\"utf-8\"><base href=\"/\">ok", "ok"),
        ("<img src=\"a.png\" onerror=\"x()\" ONLOAD='y()'>", "<img src=\"a.png\">"),
        ("<img src=a.png onerror=x()//>", "<img src=\"a.png\">"),
        ("<a href=\"javascript:x()\">l</a>", "<a>l</a>"),
        ("<a href=\" JaVaScRiPt:x()\">l</a>", "<a>l</a>"),
        ("<a href=\"java&#x09;script:x()\">l</a>", "<a>l</a>"),
        ("<a href=\"&#106;&#97;&#118;&#97;&#115;&#99;&#114;&#105;&#112;&#116;&#58;x()\">l</a>", "<a>l</a>"),
        ("<a href=\"&#106&#97&#118&#97&#115&#99&#114&#105&#112&#116&#58x()\">l</a>", "<a>l</a>"),
        ("<a href=\"javascript&colon;x()\">l</a>", "<a>l</a>"),
        ("<a href=\"vbscript:x\">l</a>", "<a>l</a>"),
        ("<a href=\"data:text/html,<script>x()</script>\">l</a>", "<a>l</a>"),
        ("<svg><a xlink:href=\"javascript:x()\">l</a></svg>", "<svg><a>l</a></svg>"),
        ("<div style=\"width: expression(alert(1))\">d</div>", "<div>d</div>"),
        ("<div style=\"background: url(javascript:x())\">d</div>", "<div>d</div>"),
        ("<a href=\"https://example.com/?a=1&amp;b=2\" title='it\"s'>l</a>", "<a href=\"https://example.com/?a=1&amp;b=2\" title='it\"s'>l</a>"),
        ("<img src=\"data:image/png;base64,AAAA\" style=\"width: 10px\">", "<img src=\"data:image/png;base64,AAAA\" style=\"width: 10px\">"),
        ("<img src=\"cid:part1@x\">", "<img src=\"cid:part1@x\">"),
        ("<!-- <script>x()</script> -->ok<!--[if IE]><script>y()</script><![endif]-->", "ok"),
        ("<!DOCTYPE html><p>ok</p>", "<p>ok</p>"),
        ("a < b and c<1", "a &lt; b and c&lt;1"),
        ("<p>unterminated <b", "<p>unterminated <b>"),
        ("<a \"onclick\"=\"x()\">l</a>", "<a>l</a>"),
        ("<iframe srcdoc=\"<script>x()</script>\"></iframe><div srcdoc=\"x\">d</div>", "<div>d</div>"),
        ("<style>p { color: red }</style><p class=\"c\">t</p>", "<style>p { color: red }</style><p class=\"c\">t</p>"),
        ("<br/><hr />", "<br /><hr />"),
    ])
    func sanitize(_ input: String, _ expected: String) {
        #expect(HTMLSanitizer.sanitize(input) == expected)
    }

    @Test func embeddableTakesBodyAndHeadStyles() {
        let html = """
        <!DOCTYPE html><html><head><title>T</title><style>.a{}</style></head>
        <body style="margin:0"><p class="a">Hi</p></body></html>
        """
        #expect(HTMLSanitizer.embeddable(html) == "<style>.a{}</style>\n<p class=\"a\">Hi</p>")
    }

    @Test func embeddableWithoutBodyStripsHead() {
        #expect(HTMLSanitizer.embeddable("<html><head><title>T</title></head><p>Hi</p></html>") == "<p>Hi</p>")
        #expect(HTMLSanitizer.embeddable("<p>Just a fragment</p>") == "<p>Just a fragment</p>")
    }

    @Test func largeInputIsFast() {
        let chunk = "<div style=\"color: #333\" onclick=\"x()\"><a href=\"https://example.com/\">link</a> text &amp; more</div>\n"
        let html = String(repeating: chunk, count: 5_000)
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = HTMLSanitizer.sanitize(html) }
        #expect(elapsed < .seconds(1), "\(elapsed)")
    }
}
