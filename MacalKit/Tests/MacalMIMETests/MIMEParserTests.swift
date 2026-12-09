import Foundation
import MacalCore
import MacalMIME
import Testing

@Suite struct MIMEParserTests {
    // MARK: - Gmail

    static let gmailAlternative = """
    MIME-Version: 1.0
    Date: Tue, 5 Mar 2024 14:03:11 +0100
    Message-ID: <CAF1x2y3zQ+abc@mail.gmail.com>
    In-Reply-To: <older-1@mail.gmail.com>
    References: <root-0@mail.gmail.com>
     <older-1@mail.gmail.com>
    Subject: Lunch on Friday?
    From: Anna Example <anna.example@gmail.com>
    To: Ben Sample <ben@example.org>, carla@example.org
    Cc: "Dan (Work)" <dan@example.com>
    Reply-To: anna.example+lists@gmail.com
    Content-Type: multipart/alternative; boundary="000000000000a1b2c3d4e5f60718"

    --000000000000a1b2c3d4e5f60718
    Content-Type: text/plain; charset="UTF-8"
    Content-Transfer-Encoding: quoted-printable

    Hi Ben,

    Are you free for lunch on Friday? The caf=C3=A9 on the corner opened agai=
    n.

    Anna

    --000000000000a1b2c3d4e5f60718
    Content-Type: text/html; charset="UTF-8"
    Content-Transfer-Encoding: quoted-printable

    <div dir=3D"ltr">Hi Ben,<div><br></div><div>Are you free for lunch on Frida=
    y? The caf=C3=A9 on the corner opened again.</div></div>

    --000000000000a1b2c3d4e5f60718--
    """

    @Test func gmailAlternative() throws {
        let message = try MIMEParser.parse(crlf(Self.gmailAlternative))
        #expect(message.subject == "Lunch on Friday?")
        #expect(message.from == [EmailAddress(name: "Anna Example", address: "anna.example@gmail.com")])
        #expect(message.to == [
            EmailAddress(name: "Ben Sample", address: "ben@example.org"),
            EmailAddress(name: nil, address: "carla@example.org"),
        ])
        #expect(message.cc == [EmailAddress(name: "Dan (Work)", address: "dan@example.com")])
        #expect(message.replyTo == [EmailAddress(name: nil, address: "anna.example+lists@gmail.com")])
        #expect(message.date == utc(2024, 3, 5, 13, 3, 11))
        #expect(message.messageID == "CAF1x2y3zQ+abc@mail.gmail.com")
        #expect(message.inReplyTo == ["older-1@mail.gmail.com"])
        #expect(message.references == ["root-0@mail.gmail.com", "older-1@mail.gmail.com"])
        #expect(message.content.plainText == """
        Hi Ben,

        Are you free for lunch on Friday? The café on the corner opened again.

        Anna

        """)
        #expect(message.content.html == """
        <div dir="ltr">Hi Ben,<div><br></div><div>Are you free for lunch on Friday? The café on the corner opened again.</div></div>

        """)
        #expect(message.content.attachments.isEmpty)
    }

    @Test func headersAreOrderedAndCaseInsensitive() throws {
        let message = try MIMEParser.parse(crlf(Self.gmailAlternative))
        #expect(message.headers.first?.name == "MIME-Version")
        #expect(message.headers["SUBJECT"] == "Lunch on Friday?")
        #expect(message.headers["content-type"] == "multipart/alternative; boundary=\"000000000000a1b2c3d4e5f60718\"")
        #expect(message.headers["references"] == "<root-0@mail.gmail.com> <older-1@mail.gmail.com>")
        #expect(message.headers["X-Missing"] == nil)
    }

    @Test func repeatedHeadersKeepEveryValue() throws {
        let raw = """
        Received: from a.example by b.example; Tue, 5 Mar 2024 14:03:11 +0100
        Received: from c.example by a.example; Tue, 5 Mar 2024 14:03:10 +0100
        Subject: =?utf-8?Q?Gr=C3=BC=C3=9Fe?=

        Body
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.headers.values("received").count == 2)
        #expect(message.headers.values("Received")[1].hasPrefix("from c.example"))
        #expect(message.headers.rawValue("subject") == "=?utf-8?Q?Gr=C3=BC=C3=9Fe?=")
        #expect(message.subject == "Grüße")
    }

    // MARK: - Outlook

    static let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

    static let outlookRelated = """
    From: =?iso-8859-1?Q?M=FCller=2C_Hans?= <hans.mueller@contoso.example>
    To: "team@example.org" <team@example.org>
    Subject: =?iso-8859-1?Q?Quartalsbericht_f=FCr_Q1?=
    Thread-Topic: =?iso-8859-1?Q?Quartalsbericht_f=FCr_Q1?=
    Date: Wed, 3 Apr 2024 08:15:42 +0000
    Message-ID: <AM0PR01MB1234ABCD5678@AM0PR01MB1234.eurprd01.prod.outlook.com>
    Content-Language: de-DE
    Content-Type: multipart/related;
    \tboundary="_004_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_";
    \ttype="multipart/alternative"
    MIME-Version: 1.0

    --_004_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_
    Content-Type: multipart/alternative;
    \tboundary="_000_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_"

    --_000_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_
    Content-Type: text/plain; charset="iso-8859-1"
    Content-Transfer-Encoding: quoted-printable

    Hallo zusammen,

    anbei der Bericht f=FCr das erste Quartal.

    Gr=FC=DFe
    Hans

    --_000_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_
    Content-Type: text/html; charset="iso-8859-1"
    Content-Transfer-Encoding: quoted-printable

    <html><body><p>Hallo zusammen,</p><img src=3D"cid:image001.png@01DA85A1.2=
    3456780"><p>Gr=FC=DFe<br>Hans</p></body></html>

    --_000_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_--

    --_004_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_
    Content-Type: image/png; name="image001.png"
    Content-Description: image001.png
    Content-Disposition: inline; filename="image001.png"; size=70;
    \tcreation-date="Wed, 03 Apr 2024 08:15:41 GMT";
    \tmodification-date="Wed, 03 Apr 2024 08:15:41 GMT"
    Content-ID: <image001.png@01DA85A1.23456780>
    Content-Transfer-Encoding: base64

    \(pngBase64)

    --_004_AM0PR01MB1234ABCD5678AM0PR01MB1234eurp_--

    """

    @Test func outlookRelatedWithCidImage() throws {
        let raw = crlf(Self.outlookRelated)
        let message = try MIMEParser.parse(raw)
        #expect(message.subject == "Quartalsbericht für Q1")
        #expect(message.from == [EmailAddress(name: "Müller, Hans", address: "hans.mueller@contoso.example")])
        #expect(message.to == [EmailAddress(name: "team@example.org", address: "team@example.org")])
        #expect(message.content.plainText == "Hallo zusammen,\n\nanbei der Bericht für das erste Quartal.\n\nGrüße\nHans\n")
        #expect(message.content.html == """
        <html><body><p>Hallo zusammen,</p><img src="cid:image001.png@01DA85A1.23456780"><p>Grüße<br>Hans</p></body></html>

        """)
        #expect(message.content.attachments == [
            AttachmentInfo(filename: "image001.png", mimeType: "image/png", size: 70,
                           contentID: "image001.png@01DA85A1.23456780", isInline: true),
        ])
        let expected = try #require(Data(base64Encoded: Self.pngBase64))
        #expect(try MIMEParser.attachmentData(raw, index: 0) == expected)
        #expect(try MIMEParser.attachmentData(raw, contentID: "cid:image001.png@01DA85A1.23456780") == expected)
        #expect(throws: MIMEError.attachmentNotFound) { try MIMEParser.attachmentData(raw, index: 1) }
        #expect(throws: MIMEError.attachmentNotFound) { try MIMEParser.attachmentData(raw, contentID: "nope") }
    }

    @Test func relatedRootFromStartParameter() throws {
        let raw = """
        Content-Type: multipart/related; boundary="b1"; start="<root@x>"

        --b1
        Content-Type: image/gif
        Content-ID: <logo@x>
        Content-Transfer-Encoding: base64

        R0lGODlhAQABAAAAACw=
        --b1
        Content-Type: text/html; charset=utf-8
        Content-ID: <root@x>

        <img src="cid:logo@x">
        --b1--
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.html == "<img src=\"cid:logo@x\">")
        #expect(message.content.plainText == nil)
        #expect(message.content.attachments == [
            AttachmentInfo(filename: nil, mimeType: "image/gif", size: 14, contentID: "logo@x", isInline: true),
        ])
    }

    // MARK: - Apple Mail

    static let appleMailAttachments = """
    From: Tim Example <tim@example.de>
    Content-Type: multipart/mixed;
    \tboundary="Apple-Mail=_5F3A1E7C-2B4D-4C8E-9A1F-0123456789AB"
    Mime-Version: 1.0 (Mac OS X Mail 16.0 \\(3774.600.62\\))
    Subject: =?utf-8?Q?=C3=9Cbersicht_M=C3=A4rz?=
    Date: Mon, 1 Apr 2024 18:22:05 +0200
    Message-Id: <8E1D3C2B-1A2B-4C5D-9E8F-ABCDEF012345@example.de>
    To: Anna Example <anna@example.org>

    This is a multi-part message in MIME format.

    --Apple-Mail=_5F3A1E7C-2B4D-4C8E-9A1F-0123456789AB
    Content-Transfer-Encoding: 7bit
    Content-Type: text/plain;
    \tcharset=us-ascii

    Here is the overview for March.

    --Apple-Mail=_5F3A1E7C-2B4D-4C8E-9A1F-0123456789AB
    Content-Disposition: attachment;
    \tfilename*=utf-8''%C3%9Cbersicht%20M%C3%A4rz.pdf
    Content-Type: application/pdf;
    \tx-unix-mode=0644;
    \tname="=?utf-8?Q?=C3=9Cbersicht_M=C3=A4rz=2Epdf?="
    Content-Transfer-Encoding: base64

    JVBERi0xLjQKJU1hY2FsIHRlc3QgZG9jdW1lbnQKJSVFT0YK
    --Apple-Mail=_5F3A1E7C-2B4D-4C8E-9A1F-0123456789AB
    Content-Disposition: attachment;
    \tfilename*0*=utf-8''Sehr%20langer%20Dateiname%20f%C3%BCr%20die%20;
    \tfilename*1*=Kalkulation%20%C3%84nderungen.xlsx
    Content-Type: application/vnd.openxmlformats-officedocument.spreadsheetml.sheet;
    \tname="Kalkulation.xlsx"
    Content-Transfer-Encoding: base64

    UEsDBCBmYWtl
    IHNwcmVhZHNo
    ZWV0IGJ5dGVz
    --Apple-Mail=_5F3A1E7C-2B4D-4C8E-9A1F-0123456789AB
    Content-Type: text/calendar; charset=utf-8; method=REQUEST
    Content-Disposition: attachment; filename="=?utf-8?B?VGVybWluLmljcw==?="

    BEGIN:VCALENDAR
    END:VCALENDAR

    --Apple-Mail=_5F3A1E7C-2B4D-4C8E-9A1F-0123456789AB--

    Epilogue that nobody reads.
    """

    @Test func appleMailAttachmentsWithRFC2231Filenames() throws {
        let raw = crlf(Self.appleMailAttachments)
        let message = try MIMEParser.parse(raw)
        #expect(message.subject == "Übersicht März")
        #expect(message.date == utc(2024, 4, 1, 16, 22, 5))
        #expect(message.messageID == "8E1D3C2B-1A2B-4C5D-9E8F-ABCDEF012345@example.de")
        #expect(message.content.plainText == "Here is the overview for March.\n")
        #expect(message.content.html == nil)
        #expect(message.content.attachments == [
            AttachmentInfo(filename: "Übersicht März.pdf", mimeType: "application/pdf", size: 36, contentID: nil, isInline: false),
            AttachmentInfo(
                filename: "Sehr langer Dateiname für die Kalkulation Änderungen.xlsx",
                mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                size: 27, contentID: nil, isInline: false
            ),
            AttachmentInfo(filename: "Termin.ics", mimeType: "text/calendar", size: 32, contentID: nil, isInline: false),
        ])
        #expect(try MIMEParser.attachmentData(raw, index: 0) == Data("%PDF-1.4\n%Macal test document\n%%EOF\n".utf8))
        #expect(try MIMEParser.attachmentData(raw, index: 1) == Data("PK\u{3}\u{4} fake spreadsheet bytes".utf8))
        #expect(try MIMEParser.attachmentData(raw, index: 2) == Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n".utf8))
    }

    @Test func encodedWordFilenameInNameParameter() throws {
        let raw = """
        Content-Type: multipart/mixed; boundary=xyz

        --xyz
        Content-Type: text/plain

        See attached.
        --xyz
        Content-Type: application/octet-stream; name="=?ISO-8859-1?Q?Pr=E4sentation?= =?ISO-8859-1?Q?_final.key?="
        Content-Transfer-Encoding: base64

        AAEC
        --xyz--
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "See attached.")
        #expect(message.content.attachments.map(\.filename) == ["Präsentation final.key"])
        #expect(message.content.attachments.map(\.size) == [3])
    }

    // MARK: - Charsets

    @Test func isoLatin1Body() throws {
        var raw = Data("Subject: Gruss\r\nContent-Type: text/plain; charset=ISO-8859-1\r\nContent-Transfer-Encoding: 8bit\r\n\r\n".utf8)
        raw.append("Grüße aus München! Das Wetter ist schön.\r\n".data(using: .isoLatin1)!)
        let message = try MIMEParser.parse(raw)
        #expect(message.content.plainText == "Grüße aus München! Das Wetter ist schön.\n")
        #expect(message.content.html == nil)
    }

    @Test func windows1252Body() throws {
        var raw = Data("Content-Type: text/plain; charset=\"windows-1252\"\r\n\r\n".utf8)
        // “Quoted” – 5 € … with smart punctuation only Windows-1252 has.
        raw.append(contentsOf: [0x93, 0x51, 0x75, 0x6F, 0x74, 0x65, 0x64, 0x94, 0x20, 0x96, 0x20, 0x35, 0x20, 0x80, 0x20, 0x85])
        let message = try MIMEParser.parse(raw)
        #expect(message.content.plainText == "\u{201C}Quoted\u{201D} \u{2013} 5 € \u{2026}")
    }

    @Test func mislabeledCharsetFallsBack() throws {
        // Declared UTF-8, actually Latin-1: falls back to Windows-1252 instead of failing.
        var raw = Data("Content-Type: text/plain; charset=utf-8\r\n\r\n".utf8)
        raw.append(contentsOf: [0x47, 0x72, 0xFC, 0xDF, 0x65])
        #expect(try MIMEParser.parse(raw).content.plainText == "Grüße")

        // Unknown charset with UTF-8 bytes.
        let unknown = crlf("Content-Type: text/plain; charset=x-made-up\n\nKöln")
        #expect(try MIMEParser.parse(unknown).content.plainText == "Köln")

        // No charset at all, UTF-8 bytes.
        #expect(try MIMEParser.parse(crlf("Subject: x\n\nSchöne Grüße")).content.plainText == "Schöne Grüße")
    }

    @Test func base64Utf8AndOtherEncodings() throws {
        let raw = """
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: BASE64

        SGFsbG8gV2VsdCwg
        c2Now7ZuZSBHcsO8w59lIQ==
        """
        #expect(try MIMEParser.parse(crlf(raw)).content.plainText == "Hallo Welt, schöne Grüße!")

        var koi = Data("Content-Type: text/plain; charset=KOI8-R\r\n\r\n".utf8)
        koi.append(contentsOf: [0xF0, 0xD2, 0xC9, 0xD7, 0xC5, 0xD4])
        #expect(try MIMEParser.parse(koi).content.plainText == "Привет")
    }

    // MARK: - Quoted-printable

    @Test func quotedPrintableSoftBreaksAndWhitespace() throws {
        let raw = "Content-Type: text/plain; charset=utf-8\n"
            + "Content-Transfer-Encoding: quoted-printable\n\n"
            + "This line is long and was wrapped by the encoder so that it st=\n"
            + "ays under seventy-six characters.\n"
            + "Trailing spaces are transport padding   \n"
            + "but an encoded one stays:=20\n"
            + "Soft break with trailing whitespace= \t\n"
            + "continues here. A lone = sign and =ZZ stay literal. =E2=82=AC 5\n"
            + "Lower-case hex =c3=a4 works too."
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == """
        This line is long and was wrapped by the encoder so that it stays under seventy-six characters.
        Trailing spaces are transport padding
        but an encoded one stays:\u{20}
        Soft break with trailing whitespacecontinues here. A lone = sign and =ZZ stay literal. € 5
        Lower-case hex ä works too.
        """)
    }

    // MARK: - format=flowed

    @Test func formatFlowed() throws {
        let raw = "Content-Type: text/plain; charset=utf-8; format=flowed\n\n"
            + "This is a flowed paragraph that the sender's client \n"
            + "wrapped at a fixed width. \n"
            + "It ends here.\n"
            + "\n"
            + "> Quoted text that was \n"
            + "> also wrapped.\n"
            + ">> Deeper quote \n"
            + ">> continues.\n"
            + " From the start of a line was space-stuffed.\n"
            + "-- \n"
            + "Signature line \n"
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == """
        This is a flowed paragraph that the sender's client wrapped at a fixed width. It ends here.

        > Quoted text that was also wrapped.
        >> Deeper quote continues.
        From the start of a line was space-stuffed.
        --\u{20}
        Signature line\u{20}
        """)
    }

    @Test func formatFlowedDelSp() throws {
        let raw = "Content-Type: text/plain; charset=\"utf-8\"; format=\"flowed\"; delsp=\"yes\"\n\n"
            + "Dieser Satz wurde mitten im Wort umbro \n"
            + "chen und wird wieder zusammengef \n"
            + "ügt.\n"
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "Dieser Satz wurde mitten im Wort umbrochen und wird wieder zusammengefügt.\n")
    }

    // MARK: - Single parts

    @Test func singleHTMLPartGivesHTMLOnly() throws {
        let raw = """
        Subject: Newsletter
        Content-Type: text/html; charset=utf-8

        <p>Only HTML here.</p>
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.html == "<p>Only HTML here.</p>")
        #expect(message.content.plainText == nil)
        #expect(message.content.attachments.isEmpty)
    }

    @Test func singlePlainPartGivesPlainOnly() throws {
        let message = try MIMEParser.parse(crlf("Subject: Hi\n\nJust text.\n"))
        #expect(message.content.plainText == "Just text.\n")
        #expect(message.content.html == nil)
    }

    @Test func singleNonTextPartIsAnAttachment() throws {
        let raw = """
        Content-Type: application/pdf; name=scan.pdf
        Content-Transfer-Encoding: base64

        JVBERi0xLjQK
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == nil)
        #expect(message.content.html == nil)
        #expect(message.content.attachments == [
            AttachmentInfo(filename: "scan.pdf", mimeType: "application/pdf", size: 9, contentID: nil, isInline: false),
        ])
    }

    // MARK: - message/rfc822

    static let forwardedMessage = """
    From: Ben Sample <ben@example.org>
    To: Anna Example <anna@example.org>
    Subject: Fwd: Invoice
    Content-Type: multipart/mixed; boundary="outer"

    --outer
    Content-Type: text/plain; charset=utf-8

    See the forwarded message below.
    --outer
    Content-Type: message/rfc822
    Content-Disposition: attachment

    From: Billing <billing@shop.example>
    To: Ben Sample <ben@example.org>
    Subject: =?utf-8?Q?Rechnung_Nr=2E_4711_/_M=C3=A4rz?=
    Content-Type: multipart/alternative; boundary="inner"

    --inner
    Content-Type: text/plain

    Inner text must not leak into the outer body.
    --inner
    Content-Type: text/html

    <p>Inner HTML</p>
    --inner--

    --outer--
    """

    @Test func nestedMessageIsAnAttachment() throws {
        let raw = crlf(Self.forwardedMessage)
        let message = try MIMEParser.parse(raw)
        #expect(message.content.plainText == "See the forwarded message below.")
        #expect(message.content.html == nil)
        #expect(message.content.attachments.count == 1)
        let attachment = try #require(message.content.attachments.first)
        #expect(attachment.filename == "Rechnung Nr. 4711 - März.eml")
        #expect(attachment.mimeType == "message/rfc822")
        #expect(attachment.isInline == false)

        let inner = try MIMEParser.attachmentData(raw, index: 0)
        #expect(inner.count == attachment.size)
        let innerMessage = try MIMEParser.parse(inner)
        #expect(innerMessage.subject == "Rechnung Nr. 4711 / März")
        #expect(innerMessage.content.plainText == "Inner text must not leak into the outer body.")
        #expect(innerMessage.content.html == "<p>Inner HTML</p>")
    }

    // MARK: - Malformed input

    @Test func missingClosingBoundary() throws {
        let raw = """
        Content-Type: multipart/mixed; boundary="cut"

        --cut
        Content-Type: text/plain

        First part.
        --cut
        Content-Type: application/octet-stream; name="data.bin"
        Content-Transfer-Encoding: base64

        AAECAwQF
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "First part.")
        #expect(message.content.attachments.map(\.size) == [6])
    }

    @Test func bareLineFeeds() throws {
        let message = try MIMEParser.parse(lf(Self.gmailAlternative))
        #expect(message.subject == "Lunch on Friday?")
        #expect(message.content.plainText == """
        Hi Ben,

        Are you free for lunch on Friday? The café on the corner opened again.

        Anna

        """)
        #expect(message.content.html?.hasPrefix("<div dir=\"ltr\">Hi Ben,") == true)

        let apple = try MIMEParser.parse(lf(Self.appleMailAttachments))
        #expect(apple.content.attachments.map(\.filename) == [
            "Übersicht März.pdf", "Sehr langer Dateiname für die Kalkulation Änderungen.xlsx", "Termin.ics",
        ])
        #expect(apple.content.attachments.map(\.size) == [36, 27, 30])
    }

    @Test func missingBoundaryParameterIsGuessed() throws {
        let raw = """
        Content-Type: multipart/alternative

        preamble
        --guess
        Content-Type: text/plain

        plain
        --guess
        Content-Type: text/html

        <b>html</b>
        --guess--
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "plain")
        #expect(message.content.html == "<b>html</b>")
    }

    @Test func multipartWithoutAnyBoundaryShowsBodyAsText() throws {
        let raw = """
        Content-Type: multipart/mixed; boundary="never-used"

        Someone sent this as multipart without parts.
        """
        #expect(try MIMEParser.parse(crlf(raw)).content.plainText == "Someone sent this as multipart without parts.")
    }

    @Test func boundaryPrefixesAndLookalikesAreNotDelimiters() throws {
        let raw = """
        Content-Type: multipart/mixed; boundary="b"

        --b
        Content-Type: multipart/alternative; boundary="b2"

        --b2
        Content-Type: text/plain

        text with a line that starts like a boundary:
        --bogus
        --b2
        Content-Type: text/html

        <p>x</p>
        --b2--
        --b--
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "text with a line that starts like a boundary:\n--bogus")
        #expect(message.content.html == "<p>x</p>")
    }

    @Test func partWithoutHeadersAndHeaderlessMessage() throws {
        let raw = """
        Content-Type: multipart/mixed; boundary=x

        --x

        default text/plain part
        --x--
        """
        #expect(try MIMEParser.parse(crlf(raw)).content.plainText == "default text/plain part")
        #expect(try MIMEParser.parse(crlf("no headers at all\nsecond line")).content.plainText == "no headers at all\nsecond line")
        #expect(throws: MIMEError.emptyMessage) { try MIMEParser.parse(Data()) }
    }

    @Test func mboxFromLineAndRaw8BitHeaders() throws {
        var raw = Data("From sender@example.org Tue Mar  5 14:03:11 2024\r\nSubject: ".utf8)
        raw.append(contentsOf: [0x47, 0x72, 0xFC, 0xDF, 0x65]) // Latin-1 "Grüße", unencoded
        raw.append(Data("\r\nFrom: Jürgen <j@example.de>\r\n\r\nBody".utf8))
        let message = try MIMEParser.parse(raw)
        #expect(message.subject == "Grüße")
        #expect(message.from == [EmailAddress(name: "Jürgen", address: "j@example.de")])
        #expect(message.content.plainText == "Body")
    }

    @Test func mixedBodyPartsAreJoinedAndInlineImagesWithoutHTMLAreNotInline() throws {
        let raw = """
        Content-Type: multipart/mixed; boundary=m

        --m
        Content-Type: text/plain

        Before the picture.
        --m
        Content-Type: image/jpeg; name=photo.jpg
        Content-Disposition: inline; filename=photo.jpg
        Content-ID: <photo@x>
        Content-Transfer-Encoding: base64

        /9j/4AAQ
        --m
        Content-Type: text/plain

        After the picture.
        --m--
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "Before the picture.\nAfter the picture.")
        #expect(message.content.attachments == [
            AttachmentInfo(filename: "photo.jpg", mimeType: "image/jpeg", size: 6, contentID: "photo@x", isInline: false),
        ])
    }

    @Test func calendarAlternativeIsKeptAsAttachment() throws {
        let raw = """
        Content-Type: multipart/alternative; boundary=alt

        --alt
        Content-Type: text/plain

        Invitation
        --alt
        Content-Type: text/html

        <p>Invitation</p>
        --alt
        Content-Type: text/calendar; method=REQUEST; charset=utf-8

        BEGIN:VCALENDAR
        END:VCALENDAR
        --alt--
        """
        let message = try MIMEParser.parse(crlf(raw))
        #expect(message.content.plainText == "Invitation")
        #expect(message.content.html == "<p>Invitation</p>")
        #expect(message.content.attachments.map(\.mimeType) == ["text/calendar"])
    }
}
