import Foundation
import MacalCore
import Testing
@testable import MacalSMTP

/// Exchanges with an in-process server on 127.0.0.1. Nothing leaves the machine.
@Suite struct SMTPClientTests {
    private func account(port: Int, host: String = "127.0.0.1", security: ConnectionSecurity = .tls,
                         auth: AuthMethod = .password) -> MailAccount {
        MailAccount(
            displayName: "Test", emailAddress: "me@fake.test", username: "me@fake.test", auth: auth,
            imap: ServerEndpoint(host: host, port: 1, security: .tls),
            smtp: ServerEndpoint(host: host, port: port, security: security)
        )
    }

    private func plaintextClient(replyTimeout: Duration = .seconds(5)) -> SMTPClient {
        var configuration = SMTPClient.Configuration(connectTimeout: .seconds(5), replyTimeout: replyTimeout)
        configuration.plaintextForTesting = true
        return SMTPClient(configuration: configuration)
    }

    private func tlsClient() throws -> SMTPClient {
        var configuration = SMTPClient.Configuration(connectTimeout: .seconds(5), replyTimeout: .seconds(5))
        configuration.tlsConfigurationOverride = try TestCertificate.clientConfiguration()
        return SMTPClient(configuration: configuration)
    }

    private func decode(_ base64: some StringProtocol) -> String {
        String(decoding: Data(base64Encoded: String(base64)) ?? Data(), as: UTF8.self)
    }

    // MARK: AUTH

    @Test func authPlain() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        try await plaintextClient().verify(account: account(port: server.port), credential: .password("correct horse"))

        let lines = server.recorder.lines
        #expect(lines.count == 3)
        #expect(lines[0].hasPrefix("EHLO "))
        #expect(lines[1].hasPrefix("AUTH PLAIN "))
        #expect(decode(lines[1].dropFirst(11)) == "\u{0}me@fake.test\u{0}correct horse")
        #expect(lines[2] == "QUIT")
    }

    @Test func authPlainWrongPassword() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.authenticationFailed(code: 535, message: "5.7.8 Bad credentials")) {
            try await plaintextClient().verify(account: account(port: server.port), credential: .password("wrong"))
        }
        #expect(server.recorder.lines.last == "QUIT")
    }

    @Test func authLoginWhenPlainIsNotOffered() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.extensions = ["AUTH LOGIN"]
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        try await plaintextClient().verify(account: account(port: server.port), credential: .password("correct horse"))

        let lines = server.recorder.lines
        #expect(lines.count == 5)
        #expect(lines[1] == "AUTH LOGIN")
        #expect(decode(lines[2]) == "me@fake.test")
        #expect(decode(lines[3]) == "correct horse")
        #expect(lines[4] == "QUIT")
    }

    @Test func noUsableMechanism() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.extensions = ["AUTH CRAM-MD5"]
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.authenticationUnsupported(advertised: ["CRAM-MD5"])) {
            try await plaintextClient().verify(account: account(port: server.port), credential: .password("x"))
        }
    }

    @Test func xoauth2Success() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        let tokens = OAuthTokens(accessToken: "good-token", refreshToken: nil, expiresAt: .distantFuture)
        try await plaintextClient().verify(account: account(port: server.port, auth: .microsoftOAuth), credential: .oauth(tokens))

        let lines = server.recorder.lines
        #expect(lines[1].hasPrefix("AUTH XOAUTH2 "))
        #expect(decode(lines[1].dropFirst(13)) == "user=me@fake.test\u{1}auth=Bearer good-token\u{1}\u{1}")
    }

    @Test func xoauth2ErrorChallenge() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        let tokens = OAuthTokens(accessToken: "expired-token", refreshToken: nil, expiresAt: .distantFuture)
        do {
            try await plaintextClient().verify(account: account(port: server.port, auth: .microsoftOAuth), credential: .oauth(tokens))
            Issue.record("expected an authentication failure")
        } catch SMTPError.authenticationFailed(let code, let message) {
            #expect(code == 535)
            #expect(message.contains("Authentication unsuccessful"))
            #expect(message.contains(#""status":"401""#))
        }
        // The client answered the 334 challenge with an empty line.
        let lines = server.recorder.lines
        #expect(lines[2] == "")
        #expect(lines.last == "QUIT")
    }

    // MARK: Sending

    @Test func fullSendTranscript() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        let message = "From: me@fake.test\nTo: a@fake.test\nSubject: Hi\n\n.hidden line\nGrüße\r\n..double\rend"
        try await plaintextClient().send(
            rawMessage: Data(message.utf8), from: "me@fake.test", recipients: ["a@fake.test", "b@fake.test"],
            account: account(port: server.port), credential: .password("correct horse")
        )

        let normalized = "From: me@fake.test\r\nTo: a@fake.test\r\nSubject: Hi\r\n\r\n.hidden line\r\nGrüße\r\n..double\r\nend\r\n"
        let lines = server.recorder.lines
        #expect(Array(lines.dropFirst(2)) == [
            "MAIL FROM:<me@fake.test> SIZE=\(normalized.utf8.count) BODY=8BITMIME",
            "RCPT TO:<a@fake.test>",
            "RCPT TO:<b@fake.test>",
            "DATA",
            "QUIT",
        ])
        let stuffed = "From: me@fake.test\r\nTo: a@fake.test\r\nSubject: Hi\r\n\r\n..hidden line\r\nGrüße\r\n...double\r\nend\r\n"
        #expect(server.recorder.messages == [Data(stuffed.utf8)])
    }

    @Test func smtputf8ForInternationalAddresses() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        try await plaintextClient().send(
            rawMessage: Data("Subject: x\r\n\r\nplain\r\n".utf8), from: "me@fake.test", recipients: ["jörg@fake.test"],
            account: account(port: server.port), credential: .password("correct horse")
        )
        #expect(server.recorder.lines[2] == "MAIL FROM:<me@fake.test> SIZE=21 SMTPUTF8")
    }

    @Test func internationalAddressWithoutSMTPUTF8() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.extensions = ["AUTH PLAIN"]
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.smtputf8Unsupported) {
            try await plaintextClient().send(
                rawMessage: Data("x\r\n".utf8), from: "me@fake.test", recipients: ["jörg@fake.test"],
                account: account(port: server.port), credential: .password("correct horse")
            )
        }
        #expect(!server.recorder.lines.contains { $0.hasPrefix("MAIL FROM") })
    }

    @Test func recipientRejectionsAreReportedAndNothingIsSent() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.rejectedRecipients = ["bad1@fake.test", "bad2@fake.test"]
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.recipientsRejected([
            SMTPRecipientRejection(recipient: "bad1@fake.test", code: 550, message: "5.1.1 <bad1@fake.test>: Recipient address rejected"),
            SMTPRecipientRejection(recipient: "bad2@fake.test", code: 550, message: "5.1.1 <bad2@fake.test>: Recipient address rejected"),
        ])) {
            try await plaintextClient().send(
                rawMessage: Data("x\r\n".utf8), from: "me@fake.test",
                recipients: ["bad1@fake.test", "ok@fake.test", "bad2@fake.test"],
                account: account(port: server.port), credential: .password("correct horse")
            )
        }
        let lines = server.recorder.lines
        #expect(!lines.contains("DATA"))
        #expect(lines.last == "QUIT")
        #expect(server.recorder.messages.isEmpty)
    }

    @Test func messageTooLarge() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.extensions = ["SIZE 10", "AUTH PLAIN"]
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.messageTooLarge(size: 24, limit: 10)) {
            try await plaintextClient().send(
                rawMessage: Data("0123456789012345678901".utf8), from: "me@fake.test", recipients: ["a@fake.test"],
                account: account(port: server.port), credential: .password("correct horse")
            )
        }
    }

    @Test func rejectedMailFrom() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.override = { $0.hasPrefix("MAIL FROM") ? ["553 5.7.1 Sender address rejected: not owned by user"] : nil }
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.rejected(command: "MAIL FROM", code: 553, message: "5.7.1 Sender address rejected: not owned by user")) {
            try await plaintextClient().send(
                rawMessage: Data("x\r\n".utf8), from: "other@fake.test", recipients: ["a@fake.test"],
                account: account(port: server.port), credential: .password("correct horse")
            )
        }
    }

    // MARK: Timeouts and connection errors

    @Test func replyTimeout() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.greeting = []
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: SMTPError.timeout) {
            try await plaintextClient(replyTimeout: .milliseconds(300)).verify(
                account: account(port: server.port), credential: .password("x")
            )
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test func connectionRefused() async throws {
        let server = try await FakeSMTPServer.start()
        let port = server.port
        await server.stop()
        await #expect(throws: SMTPError.self) {
            try await plaintextClient().verify(account: account(port: port), credential: .password("x"))
        }
    }

    // MARK: TLS

    @Test func implicitTLS() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.implicitTLS = true
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        try await tlsClient().verify(
            account: account(port: server.port, host: "localhost", security: .tls), credential: .password("correct horse")
        )
        #expect(server.recorder.lines.count == 3)
    }

    @Test func implicitTLSRejectsUntrustedCertificate() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.implicitTLS = true
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        let client = SMTPClient(configuration: .init(connectTimeout: .seconds(5), replyTimeout: .seconds(5)))
        do {
            try await client.verify(account: account(port: server.port, host: "localhost", security: .tls), credential: .password("correct horse"))
            Issue.record("expected a TLS failure")
        } catch SMTPError.tls {
        }
        #expect(server.recorder.lines.isEmpty)
    }

    @Test func startTLSUpgradesAndRepeatsEHLO() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.offerStartTLS = true
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        try await tlsClient().verify(
            account: account(port: server.port, host: "localhost", security: .startTLS), credential: .password("correct horse")
        )
        let lines = server.recorder.lines
        #expect(lines.count == 5)
        #expect(lines[0].hasPrefix("EHLO "))
        #expect(lines[1] == "STARTTLS")
        #expect(lines[2].hasPrefix("EHLO "))
        #expect(lines[3].hasPrefix("AUTH PLAIN "))
    }

    @Test func startTLSMissingRefusesToAuthenticate() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.startTLSUnavailable) {
            try await tlsClient().verify(
                account: account(port: server.port, host: "localhost", security: .startTLS), credential: .password("correct horse")
            )
        }
        #expect(!server.recorder.lines.contains { $0.hasPrefix("AUTH") })
    }

    @Test func startTLSResponseInjectionIsRejected() async throws {
        var behavior = FakeSMTPBehavior()
        behavior.offerStartTLS = true
        behavior.override = { $0 == "STARTTLS" ? ["220 2.0.0 Ready", "250 injected"] : nil }
        let server = try await FakeSMTPServer.start(behavior)
        defer { Task { await server.stop() } }
        await #expect(throws: SMTPError.protocolViolation("the server sent data after accepting STARTTLS")) {
            try await tlsClient().verify(
                account: account(port: server.port, host: "localhost", security: .startTLS), credential: .password("correct horse")
            )
        }
        #expect(!server.recorder.lines.contains { $0.hasPrefix("AUTH") })
    }
}
