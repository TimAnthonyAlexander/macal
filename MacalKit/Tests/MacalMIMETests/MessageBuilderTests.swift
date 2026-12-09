import Foundation
import MacalCore
@testable import MacalMIME
import Testing

@Suite struct MessageBuilderTests {
    static let anna = EmailAddress(name: "Anna Example", address: "anna@example.org")
    static let ben = EmailAddress(name: "Ben Sample", address: "ben@example.com")
    static let date = utc(2026, 12, 9, 14, 30, 5)
    static let berlin = TimeZone(identifier: "Europe/Berlin")!

    func build(_ message: OutgoingMessage) throws -> (built: BuiltMessage, text: String) {
        let built = try MessageBuilder.build(message, date: Self.date, messageIDDomain: "macal.test", timeZone: Self.berlin)
        return (built, String(decoding: built.raw, as: UTF8.self))
    }

    func message(
        to: [EmailAddress] = [ben], cc: [EmailAddress] = [], bcc: [EmailAddress] = [],
        subject: String = "Hello", body: String = "Hi Ben,\n\nSee you.\n\nAnna",
        attachments: [OutgoingAttachment] = [], inReplyTo: String? = nil, references: [String] = []
    ) -> OutgoingMessage {
        OutgoingMessage(from: Self.anna, to: to, cc: cc, bcc: bcc, subject: subject, body: body,
                        attachments: attachments, inReplyTo: inReplyTo, references: references)
    }

    /// Header block of the top-level message as lines.
    func headerLines(_ text: String) -> [Substring] {
        let end = text.range(of: "\r\n\r\n")!.lowerBound
        return text[..<end].split(separator: "\r\n", omittingEmptySubsequences: false)
    }

    func lines(_ text: String) -> [Substring] {
        text.split(separator: "\r\n", omittingEmptySubsequences: false)
    }

    // MARK: - Line endings and lengths

    @Test func everyLineEndsInCRLF() throws {
        let (built, _) = try build(message(
            body: "Line one\nLine two\r\nLine three\rLine four",
            attachments: [OutgoingAttachment(filename: "a.bin", mimeType: "application/octet-stream", data: Data((0..<500).map { UInt8($0 % 256) }))]
        ))
        let bytes = [UInt8](built.raw)
        for (index, byte) in bytes.enumerated() {
            if byte == 0x0A { #expect(index > 0 && bytes[index - 1] == 0x0D) }
            if byte == 0x0D { #expect(index + 1 < bytes.count && bytes[index + 1] == 0x0A) }
        }
        #expect(bytes.suffix(2) == [0x0D, 0x0A])
    }

    @Test func noLineLongerThan78() throws {
        let longWords = Array(repeating: "Verhandlungsprotokoll", count: 12).joined(separator: " ")
        let (_, text) = try build(message(
            to: (1...8).map { EmailAddress(name: "Person Number \($0)", address: "person.number.\($0)@example.com") },
            subject: "A very long subject line that keeps going " + longWords,
            body: String(repeating: "Long line without breaks ", count: 30) + "\n" + longWords,
            attachments: [OutgoingAttachment(filename: "Übersicht März 2026 – sehr langer Präsentationsname mit Umlauten.pdf",
                                             mimeType: "application/pdf", data: Data(repeating: 0xAB, count: 3000))],
            references: (1...10).map { "reference-\($0)-abcdefghij@mail.example.com" }
        ))
        for line in lines(text) {
            #expect(line.utf8.count <= 78, "\(line)")
        }
    }

    // MARK: - Headers

    @Test func basicHeaders() throws {
        let (built, text) = try build(message())
        let headers = headerLines(text)
        #expect(headers.contains("Date: Wed, 9 Dec 2026 15:30:05 +0100"))
        #expect(headers.contains("From: Anna Example <anna@example.org>"))
        #expect(headers.contains("To: Ben Sample <ben@example.com>"))
        #expect(headers.contains("Subject: Hello"))
        #expect(headers.contains("MIME-Version: 1.0"))
        #expect(headers.contains("User-Agent: Macal"))
        #expect(headers.contains("Message-ID: <\(built.messageID)>"))
        #expect(built.messageID.hasSuffix("@macal.test"))
        #expect(UUID(uuidString: String(built.messageID.split(separator: "@")[0])) != nil)
        #expect(headers.contains { $0.hasPrefix("Content-Type: multipart/alternative;") })
        #expect(!headers.contains { $0.hasPrefix("Cc:") || $0.hasPrefix("In-Reply-To:") || $0.hasPrefix("References:") })
        #expect(built.envelopeFrom == "anna@example.org")
    }

    @Test func messageIDDomainFallsBackToSenderDomain() throws {
        let built = try MessageBuilder.build(message(), date: Self.date, messageIDDomain: " ")
        #expect(built.messageID.hasSuffix("@example.org"))
    }

    @Test func bccIsExcludedFromHeadersButIsARecipient() throws {
        let secret = EmailAddress(name: "Secret Person", address: "secret@example.net")
        let (built, text) = try build(message(
            to: [Self.ben, EmailAddress(name: nil, address: "carla@example.com")],
            cc: [EmailAddress(name: nil, address: "BEN@example.com"), EmailAddress(name: nil, address: "dan@example.com")],
            bcc: [secret, EmailAddress(name: nil, address: "carla@EXAMPLE.com")]
        ))
        #expect(!text.contains("secret"))
        #expect(!text.lowercased().contains("bcc:"))
        #expect(built.recipients == ["ben@example.com", "carla@example.com", "dan@example.com", "secret@example.net"])
        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.bcc.isEmpty)
        #expect(parsed.cc.map(\.address) == ["BEN@example.com", "dan@example.com"])
    }

    @Test func replyHeadersAreFoldedAndParseBack() throws {
        let references = (1...6).map { "ref\($0).1234567890@mail.example.com" }
        let (built, text) = try build(message(inReplyTo: "<ref6.1234567890@mail.example.com>", references: references))
        let headers = headerLines(text)
        #expect(headers.contains("In-Reply-To: <ref6.1234567890@mail.example.com>"))
        let start = try #require(headers.firstIndex { $0.hasPrefix("References:") })
        #expect(headers[start + 1].hasPrefix(" <"))
        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.references == references)
        #expect(parsed.inReplyTo == ["ref6.1234567890@mail.example.com"])
        #expect(parsed.messageID == built.messageID)
    }

    // MARK: - Encoded words

    /// Every encoded-word in the header block starts and ends on the same line and is at most 75 characters.
    func checkEncodedWords(_ headers: [Substring]) {
        for line in headers {
            var rest = line[...]
            while let start = rest.range(of: "=?") {
                let afterStart = rest[start.upperBound...]
                // charset ? encoding ? text ?=
                let parts = afterStart.split(separator: "?", maxSplits: 3, omittingEmptySubsequences: false)
                #expect(parts.count == 4, "broken encoded-word in \(line)")
                guard parts.count == 4 else { return }
                #expect(parts[3].hasPrefix("="), "encoded-word not closed on its line: \(line)")
                let word = "=?" + parts[0] + "?" + parts[1] + "?" + parts[2] + "?="
                #expect(word.count <= 75)
                rest = parts[3].dropFirst()
            }
        }
    }

    @Test(arguments: [
        "Grüße aus Münster",
        "Überweisung für März: Rückfrage zur Kündigung der Wohnung in der Königstraße",
        "🎉 Party 🎂 morgen? 👨‍👩‍👧‍👦 alle eingeladen, bitte Bescheid geben bis Freitag 🙏",
        "日本語の件名はとても長くなることがありますが、正しく分割されなければなりません。テストです。",
        "Re: =?not-an-encoded-word?= stays literal",
        String(repeating: "x", count: 120),
    ])
    func subjectRoundTrip(_ subject: String) throws {
        let (built, text) = try build(message(subject: subject))
        let headers = headerLines(text)
        checkEncodedWords(headers)
        for line in headers { #expect(line.utf8.count <= 78) }
        #expect(headers.allSatisfy { $0.utf8.allSatisfy { $0 < 0x80 } })
        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.subject == subject)
    }

    @Test func mostlyASCIISubjectUsesQ() throws {
        let (_, text) = try build(message(subject: "Rückfrage zur Rechnung"))
        #expect(headerLines(text).contains("Subject: =?UTF-8?Q?R=C3=BCckfrage_zur_Rechnung?="))
    }

    @Test func mostlyNonASCIISubjectUsesB() throws {
        let (_, text) = try build(message(subject: "Grüße"))
        #expect(headerLines(text).contains("Subject: =?UTF-8?B?R3LDvMOfZQ==?="))
    }

    @Test func emojiSubjectUsesB() throws {
        let (_, text) = try build(message(subject: "🎉🎂🙏"))
        #expect(headerLines(text).contains { $0.hasPrefix("Subject: =?UTF-8?B?") })
    }

    @Test func plainLongSubjectFoldsAtSpaces() throws {
        let subject = "This subject is plain ASCII but long enough that it has to be folded onto a second line"
        let (built, text) = try build(message(subject: subject))
        let headers = headerLines(text)
        let start = try #require(headers.firstIndex { $0.hasPrefix("Subject: This") })
        #expect(headers[start + 1].hasPrefix(" "))
        #expect(!text.contains("=?"))
        #expect(try MIMEParser.parse(built.raw).subject == subject)
    }

    // MARK: - Addresses

    @Test func addressQuoting() throws {
        let to = [
            EmailAddress(name: "Doe, John", address: "john@example.com"),
            EmailAddress(name: "Jane \"JJ\" Roe", address: "jane@example.com"),
            EmailAddress(name: "Jürgen Müller", address: "juergen@example.de"),
            EmailAddress(name: "Plain Name", address: "plain@example.com"),
            EmailAddress(name: nil, address: "bare@example.com"),
            EmailAddress(name: "Space Local", address: "john doe@example.com"),
            EmailAddress(name: "Back\\slash", address: "back@example.com"),
        ]
        let (built, text) = try build(message(to: to))
        // Unfolded: continuation lines start with their folding space.
        let headerText = headerLines(text).joined()
        #expect(headerText.contains("\"Doe, John\" <john@example.com>"))
        #expect(headerText.contains("\"Jane \\\"JJ\\\" Roe\" <jane@example.com>"))
        #expect(headerText.contains("Plain Name <plain@example.com>"))
        #expect(headerText.contains("<\"john doe\"@example.com>"))
        #expect(!headerText.contains("Jürgen"))
        checkEncodedWords(headerLines(text))

        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.to.map(\.name) == ["Doe, John", "Jane \"JJ\" Roe", "Jürgen Müller", "Plain Name", nil, "Space Local", "Back\\slash"])
        #expect(parsed.to.map(\.address) == [
            "john@example.com", "jane@example.com", "juergen@example.de", "plain@example.com",
            "bare@example.com", "\"john doe\"@example.com", "back@example.com",
        ])
    }

    @Test func longNonASCIIDisplayNameIsSplit() throws {
        let name = "Prof. Dr. Hans-Günter Müller-Lüdenscheidt, Lehrstuhl für Phonetik und Sprachverarbeitung"
        let (built, text) = try build(message(to: [EmailAddress(name: name, address: "hgm@example.de")]))
        checkEncodedWords(headerLines(text))
        for line in headerLines(text) { #expect(line.utf8.count <= 78) }
        #expect(try MIMEParser.parse(built.raw).to == [EmailAddress(name: name, address: "hgm@example.de")])
    }

    @Test(arguments: ["no-at-sign", "a@b\r\nBcc: x@y.z", "@example.com", "user@", "user@exa mple.com"])
    func invalidAddressThrows(_ address: String) {
        #expect(throws: MessageBuilderError.invalidAddress(address)) {
            _ = try build(message(to: [EmailAddress(name: nil, address: address)]))
        }
    }

    @Test func headerInjectionInSubjectIsNeutralized() throws {
        let (built, text) = try build(message(subject: "Hi\r\nBcc: victim@example.com"))
        #expect(!headerLines(text).contains { $0.hasPrefix("Bcc:") })
        #expect(try MIMEParser.parse(built.raw).bcc.isEmpty)
    }

    // MARK: - Body

    @Test(arguments: [
        "Hi Ben,\n\nSee you.\n\nAnna",
        "Ends with a newline\n",
        "Trailing spaces   \nand tabs\t\nstay",
        "Equals = signs and =3D lookalikes and a lone =",
        "Grüße, Anna 🎉\n日本語",
        String(repeating: "A long line that must be soft-broken by quoted-printable. ", count: 6),
        "",
        "--=_Macal_0000\nLooks like a boundary\n--",
        ".\n..leading dots\nFrom the start",
    ])
    func plainTextRoundTrip(_ body: String) throws {
        let (built, _) = try build(message(body: body))
        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.content.plainText == body)
        #expect(parsed.content.html != nil)
        #expect(parsed.content.attachments.isEmpty)
    }

    @Test func plainASCIIBodyIs7Bit() throws {
        let (_, text) = try build(message(body: "Short and simple."))
        #expect(text.contains("Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 7bit\r\n\r\nShort and simple.\r\n--"))
    }

    @Test func quotedPrintableEncoding() {
        let encoded = BodyEncoder.quotedPrintable("Grüße = ok \n" + String(repeating: "é", count: 40))
        let encodedLines = encoded.split(separator: "\r\n", omittingEmptySubsequences: false)
        #expect(encodedLines[0] == "Gr=C3=BC=C3=9Fe =3D ok=20")
        for line in encodedLines {
            #expect(line.count <= 76)
            #expect(!line.hasSuffix(" "))
        }
        // Escapes are never split across a soft break.
        for line in encodedLines.dropLast() where line.hasSuffix("=") {
            let body = line.dropLast()
            #expect(!body.hasSuffix("=") && !body.dropLast().hasSuffix("="))
        }
    }

    @Test func htmlAlternative() throws {
        let body = """
        Hello <Ben> & "friends",

        Visit https://example.com/a?b=1&c=2 or write to mail@example.org.
        Second line

        On Monday, Ben wrote:
        > Quoted line
        >> Nested
        > Back out
        """
        let (built, _) = try build(message(body: body))
        let html = try #require(try MIMEParser.parse(built.raw).content.html)
        #expect(html.contains("Hello &lt;Ben&gt; &amp; &quot;friends&quot;,"))
        #expect(html.contains("<a href=\"https://example.com/a?b=1&amp;c=2\">https://example.com/a?b=1&amp;c=2</a>"))
        #expect(html.contains("<a href=\"mailto:mail@example.org\">mail@example.org</a>"))
        #expect(html.contains("or write to <a href=\"mailto:mail@example.org\">mail@example.org</a>.<br>\nSecond line</p>"))
        #expect(html.components(separatedBy: "<blockquote").count == 3)
        #expect(html.contains("<p>Quoted line</p>"))
        #expect(html.contains("<p>Nested</p>"))
        #expect(html.contains("-apple-system"))
        #expect(!html.contains("src="))
        #expect(!html.contains("<link"))
    }

    // MARK: - Attachments

    @Test func attachmentsRoundTrip() throws {
        let pdf = Data((0..<10_000).map { UInt8(($0 * 7) % 256) })
        let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<200).map { UInt8($0) })
        let attachments = [
            OutgoingAttachment(filename: "Übersicht März.pdf", mimeType: "application/pdf", data: pdf),
            OutgoingAttachment(filename: "photo.png", mimeType: "", data: image),
            OutgoingAttachment(filename: "🎉 Party-Einladung für alle Freunde und Bekannten aus Münster.txt",
                               mimeType: "text/plain", data: Data("Plain text attachment\r\n".utf8)),
            OutgoingAttachment(filename: "empty.dat", mimeType: "application/octet-stream", data: Data()),
        ]
        let (built, text) = try build(message(body: "See attached.", attachments: attachments))
        #expect(headerLines(text).contains { $0.hasPrefix("Content-Type: multipart/mixed;") })

        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.content.plainText == "See attached.")
        #expect(parsed.content.html != nil)
        #expect(parsed.content.attachments.map(\.filename) == attachments.map(\.filename))
        #expect(parsed.content.attachments.map(\.mimeType) == ["application/pdf", "image/png", "text/plain", "application/octet-stream"])
        for (index, attachment) in attachments.enumerated() {
            #expect(try MIMEParser.attachmentData(built.raw, index: index) == attachment.data)
            #expect(parsed.content.attachments[index].size == attachment.data.count)
        }
    }

    @Test func base64LinesAre76Characters() throws {
        let data = Data((0..<5000).map { UInt8($0 % 251) })
        let (_, text) = try build(message(attachments: [OutgoingAttachment(filename: "x.bin", mimeType: "application/octet-stream", data: data)]))
        let all = lines(text)
        let start = try #require(all.firstIndex(of: "Content-Transfer-Encoding: base64")) + 2
        let encoded = all[start...].prefix { !$0.hasPrefix("--") }
        #expect(encoded.count == (data.count + 56) / 57)
        for line in encoded.dropLast() { #expect(line.count == 76) }
        #expect(encoded.last!.count <= 76)
        #expect(Data(base64Encoded: encoded.joined()) == data)
    }

    @Test func rfc2231FilenameWithFallback() throws {
        let (_, text) = try build(message(attachments: [
            OutgoingAttachment(filename: "Grüße.pdf", mimeType: "application/pdf", data: Data([1, 2, 3])),
        ]))
        #expect(text.contains("Content-Disposition: attachment; filename=\"Grusse.pdf\";\r\n filename*=UTF-8''Gr%C3%BC%C3%9Fe.pdf"))
        #expect(text.contains("Content-Type: application/pdf; name=\"Grusse.pdf\""))
    }

    @Test func longNonASCIIFilenameUsesContinuations() throws {
        let name = "Übersicht März 2026 – sehr langer Präsentationsname mit vielen Umlauten äöü.pdf"
        let (built, text) = try build(message(attachments: [
            OutgoingAttachment(filename: name, mimeType: "application/pdf", data: Data([1])),
        ]))
        #expect(text.contains("filename*0*=UTF-8''"))
        #expect(text.contains("filename*1*="))
        #expect(try MIMEParser.parse(built.raw).content.attachments.first?.filename == name)
    }

    @Test func asciiFilenameHasNoExtendedParameter() throws {
        let (_, text) = try build(message(attachments: [
            OutgoingAttachment(filename: "report.pdf", mimeType: "application/pdf", data: Data([1])),
        ]))
        #expect(text.contains("Content-Disposition: attachment; filename=\"report.pdf\"\r\n"))
        #expect(!text.contains("filename*"))
    }

    @Test func attachedMessageRoundTrip() throws {
        let inner = crlf("From: a@example.com\nSubject: Inner\n\nInner body\n")
        let (built, text) = try build(message(attachments: [
            OutgoingAttachment(filename: "Inner.eml", mimeType: "message/rfc822", data: inner),
        ]))
        #expect(text.contains("Content-Type: message/rfc822"))
        #expect(text.contains("Content-Transfer-Encoding: 7bit"))
        #expect(try MIMEParser.parse(built.raw).content.attachments.map(\.filename) == ["Inner.eml"])
        #expect(try MIMEParser.attachmentData(built.raw, index: 0) == inner)
    }

    @Test func boundariesAreUniqueAndAbsentFromContent() throws {
        let (_, text) = try build(message(attachments: [
            OutgoingAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("abc".utf8)),
        ]))
        let boundaries = text.matches(of: #/boundary="([^"]+)"/#).map { String($0.output.1) }
        #expect(boundaries.count == 2)
        #expect(Set(boundaries).count == 2)
        for boundary in boundaries {
            // Both multiparts have two children: the header parameter, two delimiters and
            // the close delimiter, and nowhere else.
            #expect(text.components(separatedBy: boundary).count - 1 == 4)
        }
    }

    @Test func fullRoundTrip() throws {
        let original = message(
            to: [Self.ben, EmailAddress(name: "Jürgen Müller", address: "juergen@example.de")],
            cc: [EmailAddress(name: "Doe, John", address: "john@example.com")],
            bcc: [EmailAddress(name: nil, address: "hidden@example.com")],
            subject: "Grüße 🎉 – Planung für März",
            body: "Hallo zusammen,\n\nanbei die Unterlagen.\n\n> zitiert\n\nAnna\n",
            attachments: [OutgoingAttachment(filename: "Plan März.pdf", mimeType: "application/pdf", data: Data(repeating: 7, count: 100))],
            inReplyTo: "root@example.com",
            references: ["root@example.com"]
        )
        let (built, _) = try build(original)
        let parsed = try MIMEParser.parse(built.raw)
        #expect(parsed.subject == original.subject)
        #expect(parsed.from == [original.from])
        #expect(parsed.to == original.to)
        #expect(parsed.cc == original.cc)
        #expect(parsed.bcc.isEmpty)
        #expect(parsed.date == Self.date)
        #expect(parsed.content.plainText == original.body)
        #expect(parsed.content.attachments.map(\.filename) == ["Plan März.pdf"])
        #expect(try MIMEParser.attachmentData(built.raw, index: 0) == original.attachments[0].data)
        #expect(parsed.inReplyTo == ["root@example.com"])
        #expect(parsed.references == ["root@example.com"])
    }
}
