import Foundation
import GRDB
import MacalAuth
import MacalCore
import Testing
@testable import MacalLibrary

@Suite(.timeLimit(.minutes(2)))
struct AddressSuggestionTests {
    let me = makeAccount("me")

    private func makeLibrary(_ store: MailStore) -> GRDBMailLibrary {
        let pool = MailSessionPool(
            sessionFactory: FakeIMAPServer(),
            credentials: DefaultCredentialProvider(store: InMemoryCredentialStore([:])))
        return GRDBMailLibrary(store: store, accounts: InMemoryAccountRepository([me]), sessionPool: pool)
    }

    private func message(
        _ uid: UInt32, from: [EmailAddress], to: [EmailAddress] = [], cc: [EmailAddress] = [], date: Double? = nil,
        path: String = "INBOX"
    ) -> MessageSummary {
        MessageSummary(
            accountID: me.id, folderPath: path, uidValidity: 1, uid: uid, messageID: "\(uid)@example.test",
            subject: "S\(uid)", from: from, to: to, cc: cc,
            date: Date(timeIntervalSince1970: date ?? 1_800_000_000 + Double(uid)), flags: [], size: 1, hasAttachments: false)
    }

    static func address(_ name: String?, _ address: String) -> EmailAddress { EmailAddress(name: name, address: address) }

    @Test func matchesRanksAndDedupes() async throws {
        let own = Self.address("Me", "me@example.test")
        let anna = Self.address("Anna Example", "anna@example.org")
        let messages = [
            message(1, from: [anna], to: [own]),
            message(2, from: [Self.address("Anna E.", "anna@example.org")], to: [own]),
            message(3, from: [Self.address("Anna Example", "Anna@Example.org")], to: [own], cc: [anna]),
            message(4, from: [Self.address("Hannah Old", "hannah@example.net")], to: [own], date: 1_000),
            message(5, from: [Self.address("Johann", "johann@example.net")], to: [own], date: 1_900_000_000),
            message(6, from: [own], to: [Self.address(nil, "no.name@example.com")]),
        ]
        try await withTemporaryStore { store in
            try await seed(store, folders: [makeFolder(me.id, "INBOX", role: .inbox)], summaries: messages)
            let library = makeLibrary(store)

            // Anna is in three messages (counted once per message), with two spellings and two
            // names; the most used of each wins.
            let anns = await library.addressSuggestions(matching: "ANN", limit: 10)
            #expect(anns.map(\.address) == ["anna@example.org", "johann@example.net", "hannah@example.net"])
            #expect(anns.first?.name == "Anna Example")

            // The user's own address matches "example" but comes last.
            let all = await library.addressSuggestions(matching: "example", limit: 10)
            #expect(all.first?.address == "anna@example.org")
            #expect(all.last?.address == "me@example.test")
            #expect(all.count == 5)
            #expect(Set(all.map { $0.address.lowercased() }).count == all.count)

            #expect(await library.addressSuggestions(matching: "no.name", limit: 10) == [Self.address(nil, "no.name@example.com")])
            #expect(await library.addressSuggestions(matching: "example", limit: 2).count == 2)
            #expect(await library.addressSuggestions(matching: "nobody", limit: 10).isEmpty)
            #expect(await library.addressSuggestions(matching: "anna", limit: 0).isEmpty)
        }
    }

    @Test func caseAndDiacriticInsensitive() async throws {
        let jurgen = Self.address("Jürgen Müller", "j.mueller@example.de")
        try await withTemporaryStore { store in
            try await seed(store, folders: [makeFolder(me.id, "INBOX")], summaries: [message(1, from: [jurgen])])
            let library = makeLibrary(store)
            #expect(await library.addressSuggestions(matching: "muller", limit: 5) == [jurgen])
            #expect(await library.addressSuggestions(matching: "MÜLL", limit: 5) == [jurgen])
            #expect(await library.addressSuggestions(matching: "J.MUE", limit: 5) == [jurgen])
        }
    }

    @Test func followsUpdatesAndDeletes() async throws {
        try await withTemporaryStore { store in
            let original = message(1, from: [Self.address("Old Name", "old@example.org")])
            try await seed(store, folders: [makeFolder(me.id, "INBOX")], summaries: [original])
            let library = makeLibrary(store)
            #expect(await library.addressSuggestions(matching: "old", limit: 5).count == 1)

            var changed = original
            changed.from = [Self.address("New Name", "new@example.org")]
            try await store.applySync(accountID: me.id, path: "INBOX", uidValidity: 1, upserting: [changed])
            #expect(await library.addressSuggestions(matching: "old", limit: 5).isEmpty)
            #expect(await library.addressSuggestions(matching: "new", limit: 5).count == 1)

            try await store.applySync(accountID: me.id, path: "INBOX", uidValidity: 1, upserting: [], deletingUIDs: [1])
            #expect(await library.addressSuggestions(matching: "new", limit: 5).isEmpty)
            let rows = try await store.dbPool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageAddress") }
            #expect(rows == 0)
        }
    }

    @Test func migrationBackfillsExistingMessages() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "macal-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A store as it was before v3, with one cached message.
        let path = directory.appending(path: "mail.sqlite").path(percentEncoded: false)
        do {
            let queue = try DatabaseQueue(path: path)
            try MailStore.migrator.migrate(queue, upTo: "v2")
            try await queue.write { [me] db in
                try db.execute(
                    sql: "INSERT INTO folder (accountID, path, displayName, role, isSelectable) VALUES (?, 'INBOX', 'INBOX', 'inbox', 1)",
                    arguments: [me.id.uuidString])
                try db.execute(
                    sql: """
                        INSERT INTO message (accountID, folderPath, uidValidity, uid, subject, fromJSON, toJSON, ccJSON,
                            date, flags, size, hasAttachments)
                        VALUES (?, 'INBOX', 1, 1, 'Hi', ?, '[]', '[]', 1800000000, 0, 1, 0)
                        """,
                    arguments: [me.id.uuidString, #"[{"address":"zoe@example.org","name":"Zoë"}]"#])
            }
        }
        let store = try MailStore(directory: directory)
        #expect(await makeLibrary(store).addressSuggestions(matching: "zoe", limit: 5) == [Self.address("Zoë", "zoe@example.org")])
    }

    /// 10,000 cached messages with 2,000 distinct correspondents, three addresses each.
    @Test func tenThousandMessagesAnswerWithinTwentyMilliseconds() async throws {
        let first = ["Anna", "Ben", "Carla", "Dan", "Eva", "Felix", "Greta", "Hans", "Ida", "Jonas"]
        let last = ["Müller", "Schmidt", "Schneider", "Fischer", "Weber", "Meyer", "Wagner", "Becker", "Schulz", "Hoffmann"]
        func person(_ index: Int) -> EmailAddress {
            Self.address("\(first[index % 10]) \(last[(index / 10) % 10]) \(index)", "person\(index)@domain\(index % 37).example")
        }
        let own = Self.address("Me", me.emailAddress)
        let messages = (1...10_000).map { index in
            message(UInt32(index), from: [person(index * 7 % 2_000)], to: [own, person(index * 13 % 2_000)],
                    cc: [person(index * 31 % 2_000)], date: 1_700_000_000 + Double(index) * 60)
        }
        try await withTemporaryStore { store in
            try await seed(store, folders: [makeFolder(me.id, "INBOX", role: .inbox)], summaries: messages)
            let library = makeLibrary(store)
            _ = await library.addressSuggestions(matching: "warm", limit: 10)

            let clock = ContinuousClock()
            for query in ["a", "anna", "Müller", "person1", "domain3", "zzz"] {
                var worst = Duration.zero
                var result: [EmailAddress] = []
                for _ in 0..<5 {
                    let elapsed = await clock.measure { result = await library.addressSuggestions(matching: query, limit: 10) }
                    worst = max(worst, elapsed)
                }
                print("addressSuggestions(\"\(query)\"): \(result.count) results, worst of 5: \(worst)")
                #expect(worst < .milliseconds(20), "\(query): \(worst)")
            }
        }
    }
}
