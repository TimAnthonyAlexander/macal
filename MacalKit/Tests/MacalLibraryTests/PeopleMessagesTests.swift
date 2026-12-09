import Foundation
import GRDB
import MacalAuth
import MacalCore
import Testing
@testable import MacalLibrary

/// `MailStore.fetchMessages(_:fromAddresses:since:limit:)` and its library stream, against
/// temporary stores holding only the fixtures inserted here.
@Suite(.timeLimit(.minutes(1)))
struct PeopleMessagesTests {
    let account = UUID()
    let other = UUID()
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func message(
        _ accountID: UUID, _ path: String, uid: UInt32, from address: String, minutes: Double,
        messageID: String? = nil, to: [String] = []
    ) -> MessageSummary {
        var message = makeSummary(accountID, path, uid: uid, date: base.addingTimeInterval(minutes * 60))
        message.from = [EmailAddress(name: nil, address: address)]
        message.to = to.map { EmailAddress(name: nil, address: $0) }
        message.messageID = messageID ?? "\(path)/\(uid)@example.test"
        return message
    }

    private func fetch(_ store: MailStore, _ addresses: Set<String>, sinceMinutes: Double = 0, limit: Int = 50)
        async throws -> [MessageSummary] {
        try await store.dbPool.read { db in
            try MailStore.fetchMessages(
                db, fromAddresses: addresses, since: base.addingTimeInterval(sinceMinutes * 60), limit: limit)
        }
    }

    @Test func matchesSendersOnlyCaseInsensitiveAndSince() async throws {
        try await withTemporaryStore { store in
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                message(account, "INBOX", uid: 1, from: "Anna@Example.test", minutes: 10),
                message(account, "INBOX", uid: 2, from: "anna@example.test", minutes: -10),
                // Anna only as a recipient: not from her.
                message(account, "INBOX", uid: 3, from: "bob@example.test", minutes: 20, to: ["anna@example.test"]),
                message(account, "INBOX", uid: 4, from: "carol@example.test", minutes: 30),
                message(account, "INBOX", uid: 5, from: "anna@example.test", minutes: 40),
            ])
            #expect(try await fetch(store, ["anna@example.test"]).map(\.uid) == [5, 1])
            #expect(try await fetch(store, ["anna@example.test", "carol@example.test"]).map(\.uid) == [5, 4, 1])
            #expect(try await fetch(store, ["anna@example.test"], limit: 1).map(\.uid) == [5])
            #expect(try await fetch(store, ["anna@example.test"], sinceMinutes: -60).map(\.uid) == [5, 1, 2])
            #expect(try await fetch(store, ["nobody@example.test"]).isEmpty)
            #expect(try await fetch(store, []).isEmpty)
        }
    }

    @Test func copiesCollapsePerAccountPreferringInboxAndSkipTrashAndJunk() async throws {
        try await withTemporaryStore { store in
            try await seed(store, folders: [
                makeFolder(account, "INBOX", role: .inbox),
                makeFolder(account, "All Mail", role: .all),
                makeFolder(account, "Trash", role: .trash),
                makeFolder(account, "Junk", role: .junk),
                makeFolder(other, "INBOX", role: .inbox),
            ], summaries: [
                message(account, "All Mail", uid: 1, from: "anna@example.test", minutes: 5, messageID: "same@x"),
                message(account, "INBOX", uid: 7, from: "anna@example.test", minutes: 5, messageID: "same@x"),
                message(account, "Trash", uid: 2, from: "anna@example.test", minutes: 6),
                message(account, "Junk", uid: 3, from: "anna@example.test", minutes: 7),
                // The same Message-ID in another account is a separate message.
                message(other, "INBOX", uid: 9, from: "anna@example.test", minutes: 5, messageID: "same@x"),
            ])
            let found = try await fetch(store, ["anna@example.test"])
            #expect(found.count == 2)
            #expect(Set(found.map(\.accountID)) == [account, other])
            #expect(found.first { $0.accountID == account }?.folderPath == "INBOX")
        }
    }

    @Test func libraryStreamFollowsChanges() async throws {
        try await withTemporaryStore { store in
            let library = GRDBMailLibrary(
                store: store, accounts: InMemoryAccountRepository(),
                sessionPool: MailSessionPool(
                    sessionFactory: FakeIMAPServer(),
                    credentials: DefaultCredentialProvider(store: InMemoryCredentialStore()))
            )
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                message(account, "INBOX", uid: 1, from: "anna@example.test", minutes: 10),
            ])
            let stream = library.messages(fromAddresses: [" ANNA@example.test "], since: base, limit: 10)
            #expect(await firstValue(of: stream) { $0.map(\.uid) == [1] } != nil)
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                message(account, "INBOX", uid: 1, from: "anna@example.test", minutes: 10),
                message(account, "INBOX", uid: 2, from: "anna@example.test", minutes: 20),
            ])
            #expect(await firstValue(of: stream) { $0.map(\.uid) == [2, 1] } != nil)
            let empty = library.messages(fromAddresses: ["  "], since: base, limit: 10)
            #expect(await firstValue(of: empty) { _ in true } == [])
        }
    }
}
