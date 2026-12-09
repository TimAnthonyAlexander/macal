import Foundation
import MacalAuth
import MacalCore
import Testing
@testable import MacalLibrary

@Suite(.timeLimit(.minutes(1)))
struct OwnTextsAnsweredTests {
    private let me = makeAccount("me")

    private func summary(
        _ path: String, uid: UInt32, messageID: String, from: String, to: [String], minutes: Int
    ) -> MessageSummary {
        MessageSummary(
            accountID: me.id, folderPath: path, uidValidity: 1, uid: uid, messageID: messageID,
            subject: "Meeting", from: [EmailAddress(name: nil, address: from)],
            to: to.map { EmailAddress(name: nil, address: $0) }, cc: [],
            date: Date(timeIntervalSince1970: 1_765_000_000 + TimeInterval(minutes * 60)),
            flags: [], size: 1_000, hasAttachments: false)
    }

    private func raw(id: String, from: String, to: String, headers: String = "", body: String) -> Data {
        Data("""
            From: \(from)\r
            To: \(to)\r
            Subject: Meeting\r
            Message-ID: <\(id)>\r
            \(headers)Date: Tue, 08 Dec 2026 10:00:00 +0000\r
            MIME-Version: 1.0\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            \(body)\r

            """.utf8)
    }

    private func withLibrary(
        _ messages: [(MessageSummary, Data)], _ body: (GRDBMailLibrary) async throws -> Void
    ) async throws {
        try await withTemporaryStore { store in
            try await seed(store, folders: [
                makeFolder(me.id, "INBOX", role: .inbox), makeFolder(me.id, "Sent", role: .sent),
            ], summaries: messages.map(\.0))
            for (summary, data) in messages {
                try await store.storeRawBody(data, for: summary)
            }
            let library = GRDBMailLibrary(
                store: store, accounts: InMemoryAccountRepository([me]),
                sessionPool: MailSessionPool(
                    sessionFactory: FakeIMAPServer(),
                    credentials: DefaultCredentialProvider(store: InMemoryCredentialStore())))
            try await body(library)
        }
    }

    @Test func findsTheSentMessagesTheReplyAnswers() async throws {
        let offer = summary("Sent", uid: 1, messageID: "offer@example.test", from: "me@example.test",
                            to: ["anna@example.com"], minutes: 1)
        let earlier = summary("Sent", uid: 2, messageID: "earlier@example.test", from: "ME@example.test",
                              to: ["anna@example.com"], minutes: 0)
        let toBob = summary("Sent", uid: 3, messageID: "bob@example.test", from: "me@example.test",
                            to: ["bob@example.com"], minutes: 0)
        let fromOthers = summary("INBOX", uid: 4, messageID: "other@example.test", from: "carl@example.com",
                                 to: ["anna@example.com"], minutes: 0)
        let reply = summary("INBOX", uid: 5, messageID: "reply@example.com", from: "Anna@Example.com",
                            to: ["me@example.test"], minutes: 2)
        let references = "<earlier@example.test> <bob@example.test> <other@example.test> <offer@example.test>"
        try await withLibrary([
            (offer, raw(id: "offer@example.test", from: "me@example.test", to: "anna@example.com", body: "Tue, Dec 15, 2:00–3:00 PM (CET)")),
            (earlier, raw(id: "earlier@example.test", from: "me@example.test", to: "anna@example.com", body: "First")),
            (toBob, raw(id: "bob@example.test", from: "me@example.test", to: "bob@example.com", body: "Bob")),
            (fromOthers, raw(id: "other@example.test", from: "carl@example.com", to: "anna@example.com", body: "Carl")),
            (reply, raw(id: "reply@example.com", from: "anna@example.com", to: "me@example.test",
                        headers: "In-Reply-To: <offer@example.test>\r\nReferences: \(references)\r\n",
                        body: "Tuesday at 2 works.")),
        ]) { library in
            let texts = await library.ownTextsAnswered(by: reply)
            #expect(texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                == ["Tue, Dec 15, 2:00–3:00 PM (CET)", "First"])
        }
    }

    @Test func aMessageWithoutReferencesAnswersNothing() async throws {
        let reply = summary("INBOX", uid: 1, messageID: "new@example.com", from: "anna@example.com",
                            to: ["me@example.test"], minutes: 0)
        try await withLibrary([
            (reply, raw(id: "new@example.com", from: "anna@example.com", to: "me@example.test", body: "Hi")),
        ]) { library in
            #expect(await library.ownTextsAnswered(by: reply).isEmpty)
        }
    }

    @Test func threadOrderStartsWithTheDirectParent() {
        #expect(GRDBMailLibrary.threadIDs(inReplyTo: ["c"], references: ["a", "b", "c"]) == ["c", "b", "a"])
        #expect(GRDBMailLibrary.threadIDs(inReplyTo: [], references: ["a", ""]) == ["a"])
    }
}
