import Foundation
import NIOCore
import Testing
@testable import MacalSMTP

@Suite struct ReplyParsingTests {
    @Test func multiLineEHLOReply() throws {
        var parser = SMTPReplyParser()
        let lines = [
            "250-smtp.gmail.com at your service, [203.0.113.7]",
            "250-SIZE 35882577",
            "250-8BITMIME",
            "250-AUTH LOGIN PLAIN XOAUTH2 PLAIN-CLIENTTOKEN OAUTHBEARER XOAUTH",
            "250-ENHANCEDSTATUSCODES",
            "250-PIPELINING",
            "250-CHUNKING",
            "250 SMTPUTF8",
        ]
        var reply: SMTPReply?
        for (index, line) in lines.enumerated() {
            reply = try parser.feed(line)
            #expect((reply == nil) == (index < lines.count - 1))
        }
        let ehlo = try #require(reply)
        #expect(ehlo.code == 250)
        #expect(ehlo.lines.count == 8)
        #expect(!parser.hasPartialReply)

        let capabilities = SMTPCapabilities(ehlo: ehlo)
        #expect(capabilities.authMechanisms == ["LOGIN", "PLAIN", "XOAUTH2", "PLAIN-CLIENTTOKEN", "OAUTHBEARER", "XOAUTH"])
        #expect(capabilities.maxSize == 35_882_577)
        #expect(capabilities.eightBitMIME)
        #expect(capabilities.smtpUTF8)
        #expect(capabilities.pipelining)
        #expect(!capabilities.startTLS)
    }

    @Test func legacyAuthEqualsSyntaxAndBareCode() throws {
        var parser = SMTPReplyParser()
        _ = try parser.feed("250-mail.example.org")
        _ = try parser.feed("250-AUTH=LOGIN PLAIN")
        _ = try parser.feed("250-STARTTLS")
        let reply = try #require(try parser.feed("250 SIZE"))
        let capabilities = SMTPCapabilities(ehlo: reply)
        #expect(capabilities.authMechanisms == ["LOGIN", "PLAIN"])
        #expect(capabilities.startTLS)
        #expect(capabilities.maxSize == 0)

        let bare = try #require(try parser.feed("221"))
        #expect(bare.code == 221)
        #expect(bare.lines == [""])
    }

    @Test func malformedLinesAreRejected() {
        var parser = SMTPReplyParser()
        #expect(throws: SMTPError.self) { try parser.feed("hello") }
        var mixed = SMTPReplyParser()
        _ = try? mixed.feed("250-first")
        #expect(throws: SMTPError.self) { try mixed.feed("251 second") }
        var badSeparator = SMTPReplyParser()
        #expect(throws: SMTPError.self) { try badSeparator.feed("250+x") }
    }
}

@Suite struct DataEncodingTests {
    private func bytes(_ string: String) -> Data { Data(string.utf8) }

    @Test func normalizesEveryLineEndingToCRLF() {
        #expect(SMTPEncoding.normalizeLineEndings(bytes("a\nb\r\nc\rd")) == bytes("a\r\nb\r\nc\r\nd\r\n"))
        #expect(SMTPEncoding.normalizeLineEndings(bytes("a\r\r\nb\n\n")) == bytes("a\r\n\r\nb\r\n\r\n"))
        #expect(SMTPEncoding.normalizeLineEndings(bytes("end\r")) == bytes("end\r\n"))
        #expect(SMTPEncoding.normalizeLineEndings(bytes("done\r\n")) == bytes("done\r\n"))
        #expect(SMTPEncoding.normalizeLineEndings(Data()) == Data())
    }

    @Test func dotStuffsLinesStartingWithADot() {
        let input = bytes(".leading\r\nmiddle.dot\r\n.\r\n..two\r\nlast\r\n")
        #expect(SMTPEncoding.dotStuff(input) == bytes("..leading\r\nmiddle.dot\r\n..\r\n...two\r\nlast\r\n"))
    }

    @Test func dataPayloadIsTerminated() {
        let normalized = SMTPEncoding.normalizeLineEndings(bytes("Subject: x\n\n.\nbody"))
        #expect(SMTPEncoding.dataPayload(for: normalized) == bytes("Subject: x\r\n\r\n..\r\nbody\r\n.\r\n"))
    }

    @Test func headerSectionStopsAtTheFirstEmptyLine() {
        let message = bytes("Subject: Grüße\r\n\r\nBody\r\n")
        #expect(SMTPEncoding.headerSection(of: message) == bytes("Subject: Grüße"))
        #expect(SMTPEncoding.containsEightBit(SMTPEncoding.headerSection(of: message)))
    }

    @Test func addressValidation() throws {
        #expect(try SMTPEncoding.validatedPath(" a@b.c ") == "a@b.c")
        #expect(throws: SMTPError.self) { try SMTPEncoding.validatedPath("") }
        #expect(throws: SMTPError.self) { try SMTPEncoding.validatedPath("no-at-sign") }
        #expect(throws: SMTPError.self) { try SMTPEncoding.validatedPath("a@b.c>\r\nRCPT TO:<x@y.z") }
        #expect(throws: SMTPError.self) { try SMTPEncoding.validatedPath("<a@b.c>") }
    }

    @Test func saslEncodings() {
        #expect(SMTPEncoding.plainResponse(username: "user", password: "pass") == "AHVzZXIAcGFzcw==")
        let xoauth = SMTPEncoding.xoauth2Response(username: "someuser@example.com", accessToken: "ya29.vF9dft4qmTc2Nvb3RlckBhdHRhdmlzdGEuY29tCg")
        // Example from Google's XOAUTH2 protocol documentation.
        #expect(xoauth == "dXNlcj1zb21ldXNlckBleGFtcGxlLmNvbQFhdXRoPUJlYXJlciB5YTI5LnZGOWRmdDRxbVRjMk52YjNSbGNrQmhkSFJoZG1semRHRXVZMjl0Q2cBAQ==")
        #expect(SMTPEncoding.decodeChallenge("eyJzdGF0dXMiOiI0MDAifQ==") == #"{"status":"400"}"#)
    }
}

@Suite struct EHLODomainTests {
    @Test func usesValidFQDNs() {
        #expect(SMTPEncoding.ehloDomain(hostName: "mail.example.com", localAddress: nil) == "mail.example.com")
    }

    @Test func neverSendsTheRawComputerName() throws {
        let v4 = try SocketAddress(ipAddress: "192.168.1.20", port: 50000)
        #expect(SMTPEncoding.ehloDomain(hostName: "MacBook Pro M3", localAddress: v4) == "[192.168.1.20]")
        #expect(SMTPEncoding.ehloDomain(hostName: "Tims-MacBook-Pro.local", localAddress: v4) == "[192.168.1.20]")
        #expect(SMTPEncoding.ehloDomain(hostName: "localhost", localAddress: v4) == "[192.168.1.20]")
        let v6 = try SocketAddress(ipAddress: "2001:db8::1", port: 50000)
        #expect(SMTPEncoding.ehloDomain(hostName: nil, localAddress: v6) == "[IPv6:2001:db8::1]")
        #expect(SMTPEncoding.ehloDomain(hostName: nil, localAddress: nil) == "[127.0.0.1]")
    }

    @Test func fqdnRules() {
        #expect(SMTPEncoding.isValidFQDN("a-b.example.org"))
        #expect(SMTPEncoding.isValidFQDN("host.example.org."))
        #expect(!SMTPEncoding.isValidFQDN("-bad.example.org"))
        #expect(!SMTPEncoding.isValidFQDN("under_score.example.org"))
        #expect(!SMTPEncoding.isValidFQDN("10.0.0.1"))
        #expect(!SMTPEncoding.isValidFQDN("single"))
    }
}
