import Foundation
import MacalCore
@testable import MacalMIME
import Testing

@Suite struct ReplyBuilderTests {
    static let me = EmailAddress(name: "Ben Sample", address: "ben@example.com")
    static let myAlias = EmailAddress(name: nil, address: "Ben.Alias@Example.net")
    static let utcZone = TimeZone(identifier: "UTC")!

    static let original = """
    Date: Tue, 8 Dec 2026 14:05:00 +0000
    Message-ID: <msg-2@example.org>
    In-Reply-To: <msg-1@example.org>
    References: <msg-0@example.org> <msg-1@example.org>
    Subject: AW: Re: Projekt Übersicht
    From: Anna Example <anna@example.org>
    To: Ben Sample <ben@example.com>, Carla <carla@example.org>, ben.alias@example.net
    Cc: Dan <dan@example.org>, carla@example.org, BEN@example.com
    Content-Type: text/plain; charset=utf-8

    Hi Ben,

    > earlier quote
    Thanks!

    """

    func parse(_ text: String) throws -> ParsedMessage {
        try MIMEParser.parse(crlf(text))
    }

    // MARK: - Subject prefixes

    @Test(arguments: [
        ("Hello", "Re: Hello"),
        ("Re: Hello", "Re: Hello"),
        ("RE: re: Hello", "Re: Hello"),
        ("AW: Hello", "Re: Hello"),
        ("aw: Re: AW: Hello", "Re: Hello"),
        ("Re[2]: Hello", "Re: Hello"),
        ("Re : Hello", "Re: Hello"),
        ("Fwd: Hello", "Re: Fwd: Hello"),
        ("Remarks: Hello", "Re: Remarks: Hello"),
        ("", "Re: "),
    ])
    func replySubject(_ input: String, _ expected: String) {
        #expect(ReplyBuilder.replySubject(input) == expected)
    }

    @Test(arguments: [
        ("Hello", "Fwd: Hello"),
        ("Fwd: Hello", "Fwd: Hello"),
        ("FW: Hello", "Fwd: Hello"),
        ("fw: WG: Fwd: Hello", "Fwd: Hello"),
        ("WG: Hello", "Fwd: Hello"),
        ("Re: Hello", "Fwd: Re: Hello"),
    ])
    func forwardSubject(_ input: String, _ expected: String) {
        #expect(ReplyBuilder.forwardSubject(input) == expected)
    }

    // MARK: - Reply

    @Test func replyGoesToSender() throws {
        let draft = ReplyBuilder.reply(to: try parse(Self.original), from: Self.me, timeZone: Self.utcZone)
        #expect(draft.from == Self.me)
        #expect(draft.to == [EmailAddress(name: "Anna Example", address: "anna@example.org")])
        #expect(draft.cc.isEmpty)
        #expect(draft.bcc.isEmpty)
        #expect(draft.subject == "Re: Projekt Übersicht")
        #expect(draft.inReplyTo == "msg-2@example.org")
        #expect(draft.references == ["msg-0@example.org", "msg-1@example.org", "msg-2@example.org"])
        #expect(draft.attachments.isEmpty)
        #expect(draft.body == "")
        let quoted = try #require(draft.quoted)
        #expect(quoted.attribution == "On Dec 8, 2026 at 2:05 PM, Anna Example wrote:")
        #expect(quoted.text == "Hi Ben,\n\n> earlier quote\nThanks!")
        #expect(quoted.html == nil)
        #expect(!quoted.isForward)
        #expect(MessageBuilder.plainText(draft) == """
        On Dec 8, 2026 at 2:05 PM, Anna Example wrote:
        > Hi Ben,
        >
        >> earlier quote
        > Thanks!

        """)
    }

    @Test func replyHonorsReplyTo() throws {
        let text = Self.original.replacingOccurrences(of: "Content-Type:", with: "Reply-To: List <list@example.org>\nContent-Type:")
        let original = try parse(text)
        let reply = ReplyBuilder.reply(to: original, from: Self.me)
        #expect(reply.to == [EmailAddress(name: "List", address: "list@example.org")])
        let all = ReplyBuilder.replyAll(to: original, from: Self.me, ownAddresses: [Self.myAlias])
        #expect(all.to.map(\.address) == ["list@example.org", "carla@example.org"])
        #expect(!all.to.contains { $0.address == "anna@example.org" })
    }

    @Test func replyAllExcludesSelfAndDedupes() throws {
        let draft = ReplyBuilder.replyAll(to: try parse(Self.original), from: Self.me, ownAddresses: [Self.myAlias])
        #expect(draft.to.map(\.address) == ["anna@example.org", "carla@example.org"])
        #expect(draft.cc.map(\.address) == ["dan@example.org"])
        #expect(draft.subject == "Re: Projekt Übersicht")
    }

    @Test func replyAllWithoutAliasKeepsAlias() throws {
        let draft = ReplyBuilder.replyAll(to: try parse(Self.original), from: Self.me)
        #expect(draft.to.map(\.address) == ["anna@example.org", "carla@example.org", "ben.alias@example.net"])
    }

    @Test func replyToOwnSentMessageGoesToItsRecipients() throws {
        let sent = try parse("""
        Message-ID: <sent-1@example.com>
        Subject: Question
        From: Ben Sample <ben@example.com>
        To: Anna <anna@example.org>
        Cc: Dan <dan@example.org>

        Any news?
        """)
        let reply = ReplyBuilder.reply(to: sent, from: Self.me)
        #expect(reply.to.map(\.address) == ["anna@example.org"])
        let all = ReplyBuilder.replyAll(to: sent, from: Self.me)
        #expect(all.to.map(\.address) == ["anna@example.org"])
        #expect(all.cc.map(\.address) == ["dan@example.org"])
        #expect(reply.references == ["sent-1@example.com"])
        #expect(reply.quoted?.attribution == "Ben Sample wrote:")
        #expect(reply.quoted?.text == "Any news?")
    }

    @Test func replyAllPromotesCcWhenToIsEmpty() throws {
        let original = try parse("""
        Subject: Hi
        From: Ben Sample <ben@example.com>
        To: ben@example.com
        Cc: Dan <dan@example.org>

        Note to self
        """)
        let draft = ReplyBuilder.replyAll(to: original, from: Self.me)
        #expect(draft.to.map(\.address) == ["dan@example.org"])
        #expect(draft.cc.isEmpty)
    }

    @Test func referencesFallBackToInReplyTo() throws {
        let original = try parse("""
        Message-ID: <b@example.org>
        In-Reply-To: <a@example.org>
        Subject: Hi
        From: anna@example.org

        Text
        """)
        let draft = ReplyBuilder.reply(to: original, from: Self.me)
        #expect(draft.references == ["a@example.org", "b@example.org"])
        #expect(draft.inReplyTo == "b@example.org")
    }

    @Test func htmlOnlyOriginalIsQuotedAsText() throws {
        let original = try parse("""
        Subject: Newsletter
        From: News <news@example.org>
        Content-Type: text/html; charset=utf-8

        <html><head><style>p { color: red; }</style><title>T</title></head>
        <body><p>Hello &amp; welcome,</p><p>Caf&eacute; &#8364;5 &#x1F389;<br>Second   line</p>
        <script>alert(1)</script><div>Visit <a href="https://example.com">us</a></div></body></html>
        """)
        let draft = ReplyBuilder.reply(to: original, from: Self.me)
        #expect(draft.body == "")
        #expect(draft.quoted?.text == "Hello & welcome,\n\nCafé €5 🎉\nSecond line\n\nVisit us")
        #expect(draft.quoted?.html?.contains("<a href=\"https://example.com\">us</a>") == true)
        #expect(MessageBuilder.plainText(draft) == """
        News wrote:
        > Hello & welcome,
        >
        > Café €5 🎉
        > Second line
        >
        > Visit us

        """)

        // The HTML quote keeps the original's markup and style, without its script.
        let html = try #require(try MIMEParser.parse(try MessageBuilder.build(draft, messageIDDomain: "example.com").raw).content.html)
        #expect(html.contains("<blockquote type=\"cite\""))
        #expect(html.contains("<style>p { color: red; }</style>"))
        #expect(html.contains("<p>Hello &amp; welcome,</p>"))
        #expect(!html.contains("alert(1)"))
        #expect(!html.contains("<title>"))
    }

    @Test func replyDraftBuildsAndThreads() throws {
        var draft = ReplyBuilder.replyAll(
            to: try parse(Self.original), from: Self.me, ownAddresses: [Self.myAlias], timeZone: Self.utcZone)
        draft.body = "Sounds good.\n\n-- \nBen\n"
        let built = try MessageBuilder.build(draft, messageIDDomain: "example.com")
        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.subject == "Re: Projekt Übersicht")
        #expect(parsed.inReplyTo == ["msg-2@example.org"])
        #expect(parsed.references == ["msg-0@example.org", "msg-1@example.org", "msg-2@example.org"])
        #expect(parsed.content.plainText == "Sounds good.\n\n-- \nBen\n\n"
            + "On Dec 8, 2026 at 2:05 PM, Anna Example wrote:\n> Hi Ben,\n>\n>> earlier quote\n> Thanks!\n")
    }

    // MARK: - Forward

    @Test func forwardCarriesAttachmentsAndHeaderBlock() throws {
        let pdf = Data((0..<3000).map { UInt8($0 % 256) })
        let source = OutgoingMessage(
            from: EmailAddress(name: "Anna Example", address: "anna@example.org"),
            to: [Self.me, EmailAddress(name: nil, address: "carla@example.org")],
            subject: "WG: Fw: Unterlagen März",
            body: "Anbei.\n\nAnna",
            attachments: [
                OutgoingAttachment(filename: "Plan März.pdf", mimeType: "application/pdf", data: pdf),
                OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", data: Data("n\r\n".utf8)),
            ]
        )
        let raw = try MessageBuilder.build(source, date: utc(2026, 3, 2, 9, 15), messageIDDomain: "example.org").raw
        let original = try MIMEParser.parse(raw)

        let draft = try ReplyBuilder.forward(original, raw: raw, from: Self.me, timeZone: Self.utcZone)
        #expect(draft.subject == "Fwd: Unterlagen März")
        #expect(draft.to.isEmpty && draft.cc.isEmpty && draft.bcc.isEmpty)
        #expect(draft.inReplyTo == original.messageID)
        #expect(draft.attachments == source.attachments)
        #expect(draft.body == "")
        #expect(draft.quoted?.isForward == true)
        #expect(draft.quoted?.html != nil)
        #expect(MessageBuilder.plainText(draft) == """
        Begin forwarded message:

        From: Anna Example <anna@example.org>
        Subject: WG: Fw: Unterlagen März
        Date: Mar 2, 2026 at 9:15 AM
        To: Ben Sample <ben@example.com>, carla@example.org

        Anbei.

        Anna

        """)

        // The forward itself builds and parses back with the same attachments.
        var outgoing = draft
        outgoing.to = [EmailAddress(name: nil, address: "dan@example.org")]
        let forwarded = try MessageBuilder.build(outgoing, messageIDDomain: "example.com").raw
        let parsed = try MIMEParser.parse(forwarded)
        #expect(parsed.content.attachments.map(\.filename) == ["Plan März.pdf", "notes.txt"])
        #expect(try MIMEParser.attachmentData(forwarded, index: 0) == pdf)
    }

    @Test func forwardNamesUnnamedAttachments() throws {
        let raw = crlf("""
        Subject: Scan
        From: scanner@example.org
        Content-Type: multipart/mixed; boundary="b"

        --b
        Content-Type: text/plain

        Scanned.
        --b
        Content-Type: application/pdf
        Content-Transfer-Encoding: base64

        AQID
        --b--
        """)
        let draft = try ReplyBuilder.forward(try MIMEParser.parse(raw), raw: raw, from: Self.me)
        #expect(draft.attachments == [OutgoingAttachment(filename: "Attachment 1.pdf", mimeType: "application/pdf", data: Data([1, 2, 3]))])
    }
}
