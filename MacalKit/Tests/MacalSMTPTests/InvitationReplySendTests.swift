import Foundation
import MacalCore
import MacalMIME
import Testing
@testable import MacalSMTP

/// An invitation reply sent to the in-process fake server on 127.0.0.1. Nothing leaves the machine.
@Suite struct InvitationReplySendTests {
    private let invitation = """
        BEGIN:VCALENDAR\r
        METHOD:REQUEST\r
        PRODID:Microsoft Exchange Server 2010\r
        VERSION:2.0\r
        BEGIN:VEVENT\r
        ORGANIZER;CN=Bob Builder:mailto:bob@contoso.example\r
        ATTENDEE;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE;CN=Me:mailto:me@fake.test\r
        UID:040000008200E00074C5B7101A82E008\r
        SEQUENCE:1\r
        SUMMARY;LANGUAGE=en-US:Budget\r
        DTSTART:20270112T090000Z\r
        DTEND:20270112T100000Z\r
        DTSTAMP:20261209T101500Z\r
        END:VEVENT\r
        END:VCALENDAR\r

        """

    @Test func replyGoesToTheOrganizer() async throws {
        let server = try await FakeSMTPServer.start()
        defer { Task { await server.stop() } }
        var configuration = SMTPClient.Configuration(connectTimeout: .seconds(5), replyTimeout: .seconds(5))
        configuration.plaintextForTesting = true
        let account = MailAccount(
            displayName: "Test", emailAddress: "me@fake.test", username: "me@fake.test", auth: .password,
            imap: ServerEndpoint(host: "127.0.0.1", port: 1, security: .tls),
            smtp: ServerEndpoint(host: "127.0.0.1", port: server.port, security: .tls)
        )

        let parsed = try #require(Invitation(data: Data(invitation.utf8)))
        let reply = try InvitationReply.message(
            for: parsed, answer: .accept, from: EmailAddress(name: "Me", address: "me@fake.test"),
            ownAddresses: ["me@fake.test"], stamp: Date(timeIntervalSince1970: 1_796_000_000), inReplyTo: "invite@contoso.example")
        let built = try MessageBuilder.build(reply, messageIDDomain: "fake.test")
        try await SMTPClient(configuration: configuration).send(
            rawMessage: built.raw, from: built.envelopeFrom, recipients: built.recipients,
            account: account, credential: .password("correct horse"))

        let lines = server.recorder.lines
        #expect(lines.contains("RCPT TO:<bob@contoso.example>"))
        #expect(lines.contains { $0.hasPrefix("MAIL FROM:<me@fake.test>") })
        let message = try #require(server.recorder.messages.first)
        let text = String(decoding: message, as: UTF8.self)
        #expect(text.contains("Subject: Accepted: Budget"))
        #expect(text.contains("Content-Type: text/calendar; charset=utf-8; method=REPLY"))
        #expect(text.contains("ATTENDEE;CN=Me;PARTSTAT=ACCEPTED:mailto:me@fake.test"))

        // The organizer's client reads the REPLY back out of the delivered message.
        let content = try MIMEParser.parse(message).content
        let index = try #require(content.attachments.firstIndex { $0.mimeType == "text/calendar" })
        let calendar = try #require(ICalendar.parse(try MIMEParser.attachmentData(message, index: index)))
        #expect(calendar.method == "REPLY")
        #expect(calendar.events.first?.uid == "040000008200E00074C5B7101A82E008")
        #expect(calendar.events.first?.sequence == 1)
        #expect(calendar.events.first?.attendees.first?.status == .accepted)
    }
}
