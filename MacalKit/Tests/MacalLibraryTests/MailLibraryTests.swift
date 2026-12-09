import Foundation
import MacalAuth
import MacalCore
import Testing
@testable import MacalLibrary

@Suite(.timeLimit(.minutes(1)))
struct MailLibraryTests {
    let accountA = makeAccount("a")
    let accountB = makeAccount("b")

    private func makeLibrary(_ store: MailStore, server: FakeIMAPServer = FakeIMAPServer()) -> GRDBMailLibrary {
        let repository = InMemoryAccountRepository([accountA, accountB])
        let credentials = InMemoryCredentialStore([accountA.id: .password("a"), accountB.id: .password("b")])
        let pool = MailSessionPool(sessionFactory: server, credentials: DefaultCredentialProvider(store: credentials))
        return GRDBMailLibrary(store: store, accounts: repository, sessionPool: pool)
    }

    @Test func unifiedInboxMergesAccountsNewestFirst() async throws {
        try await withTemporaryStore { store in
            let base = Date(timeIntervalSince1970: 1_800_000_000)
            let a = (1...3).map { makeSummary(accountA.id, "INBOX", uid: $0, date: base.addingTimeInterval(Double($0) * 10)) }
            let b = (1...3).map { makeSummary(accountB.id, "Inbox", uid: $0, date: base.addingTimeInterval(Double($0) * 10 + 5)) }
            let sent = [makeSummary(accountA.id, "Sent", uid: 1, date: base.addingTimeInterval(1_000))]
            try await seed(
                store,
                folders: [makeFolder(accountA.id, "INBOX", role: .inbox), makeFolder(accountA.id, "Sent", role: .sent),
                          makeFolder(accountB.id, "Inbox", role: .inbox)],
                summaries: a + b + sent)
            let library = makeLibrary(store)

            let all = try #require(await firstValue(of: library.messages(role: .inbox, limit: 100)) { _ in true })
            #expect(all.count == 6)
            #expect(all.map(\.date) == all.map(\.date).sorted(by: >))
            #expect(Set(all.map(\.accountID)) == [accountA.id, accountB.id])
            #expect(all.allSatisfy { $0.folderPath != "Sent" })

            let limited = try #require(await firstValue(of: library.messages(role: .inbox, limit: 2)) { _ in true })
            #expect(limited.map(\.id) == [b[2].id, a[2].id])
        }
    }

    @Test func streamsEmitCurrentValueThenChanges() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(accountA.id, "INBOX", role: .inbox)
            try await seed(store, folders: [inbox], summaries: [makeSummary(accountA.id, "INBOX", uid: 1)])
            let library = makeLibrary(store)

            var messages = library.messages(folderID: inbox.id, limit: 50).makeAsyncIterator()
            let initial = await messages.next()
            #expect(initial?.map(\.uid) == [1])

            var folders = library.folders(accountID: accountA.id).makeAsyncIterator()
            #expect(await folders.next()?.map(\.path) == ["INBOX"])

            var unseen = library.unseenCounts().makeAsyncIterator()
            #expect(await unseen.next() == [inbox.id: 0])

            try await store.applySync(
                accountID: accountA.id, path: "INBOX", uidValidity: 1,
                upserting: [makeSummary(accountA.id, "INBOX", uid: 2)], highestSyncedUID: 2)
            #expect(await messages.next()?.map(\.uid) == [2, 1])

            _ = try await store.beginFolderSync(
                accountID: accountA.id, path: "INBOX",
                status: FolderStatus(uidValidity: 1, uidNext: 3, messageCount: 2, unseenCount: 2))
            #expect(await unseen.next() == [inbox.id: 2])

            try await store.replaceFolders(accountID: accountA.id, with: [inbox, makeFolder(accountA.id, "Archive", role: .archive)])
            #expect(await folders.next()?.map(\.path) == ["INBOX", "Archive"])
        }
    }

    @Test func contentDownloadsOnceThenServesFromCache() async throws {
        try await withTemporaryStore { store in
            let server = FakeIMAPServer()
            let inbox = makeFolder(accountA.id, "INBOX", role: .inbox)
            server.addFolder(inbox)
            server.addMessages(accountA.id, "INBOX", count: 1, raw: rawMessage(subject: "Hello", body: "Body text here"))
            let summary = makeSummary(accountA.id, "INBOX", uid: 1)
            try await seed(store, folders: [inbox], summaries: [summary])
            let library = makeLibrary(store, server: server)

            let first = try await library.content(of: summary)
            #expect(first.plainText?.contains("Body text here") == true)
            #expect(server.state.withLock { $0.rawFetchCount } == 1)
            #expect(try await store.rawBody(for: summary) != nil)

            let second = try await library.content(of: summary)
            #expect(second == first)
            #expect(server.state.withLock { $0.rawFetchCount } == 1)

            // A message whose folder's UIDVALIDITY moved on is not fetched by UID.
            var stale = summary
            stale.uidValidity = 99
            stale.uid = 2
            await #expect(throws: MailLibraryError.messageUnavailable) { try await library.content(of: stale) }
        }
    }

    @Test func contentStoresPreviewWhenMissing() async throws {
        try await withTemporaryStore { store in
            let server = FakeIMAPServer()
            let inbox = makeFolder(accountA.id, "INBOX", role: .inbox)
            server.addFolder(inbox)
            let body = "Lunch tomorrow?\r\n\r\nOn Mon, Dec 7, 2026 at 9:00 AM Sender wrote:\r\n> earlier"
            server.addMessages(accountA.id, "INBOX", count: 2, raw: rawMessage(subject: "Hi", body: body))
            var withPreview = makeSummary(accountA.id, "INBOX", uid: 2)
            withPreview.preview = "Fetched preview"
            let without = makeSummary(accountA.id, "INBOX", uid: 1)
            try await seed(store, folders: [inbox], summaries: [without, withPreview])
            let library = makeLibrary(store, server: server)

            _ = try await library.content(of: without)
            _ = try await library.content(of: withPreview)
            let rows = try #require(await firstValue(of: library.messages(folderID: inbox.id, limit: 10)) { _ in true })
            #expect(rows.first { $0.uid == 1 }?.preview == "Lunch tomorrow?")
            #expect(rows.first { $0.uid == 2 }?.preview == "Fetched preview")
        }
    }

    @Test func folderIDParsingKeepsPipesInPath() {
        let id = UUID()
        let parsed = GRDBMailLibrary.parseFolderID("\(id.uuidString)|Work|2026")
        #expect(parsed?.0 == id)
        #expect(parsed?.1 == "Work|2026")
        #expect(GRDBMailLibrary.parseFolderID("nonsense") == nil)
    }
}
