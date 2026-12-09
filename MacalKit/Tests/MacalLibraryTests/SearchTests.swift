import Foundation
import GRDB
import MacalAuth
import MacalCore
import MacalIMAP
import Testing
@testable import MacalLibrary

/// The calendar local search tests read `before:`/`after:` in.
private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func hits(
    _ store: MailStore, _ text: String, scope: SearchScope = .allMail, limit: Int = 50
) async throws -> [MessageSummary] {
    try await store.dbPool.read { db in
        try MailStore.fetchSearch(db, query: SearchQueryParser.parse(text), scope: scope, limit: limit, calendar: utc)
    }
}

private func hitUIDs(_ store: MailStore, _ text: String, scope: SearchScope = .allMail) async throws -> [UInt32] {
    try await hits(store, text, scope: scope).map(\.uid)
}

/// Index rows and message rows, which must always be equal.
private func counts(_ store: MailStore) async throws -> (index: Int, messages: Int) {
    try await store.dbPool.read { db in
        (
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageSearch") ?? -1,
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? -1
        )
    }
}

private func summary(
    _ accountID: UUID, _ path: String, uid: UInt32, subject: String, from: EmailAddress? = nil,
    date: Date? = nil, preview: String? = nil, flags: MessageFlags = [], hasAttachments: Bool = false,
    messageID: String? = nil
) -> MessageSummary {
    var message = makeSummary(accountID, path, uid: uid, date: date, flags: flags, subject: subject)
    // Unique per folder unless given: equal Message-IDs collapse into one search hit.
    message.messageID = messageID ?? "\(path)/\(uid)@example.test"
    if let from { message.from = [from] }
    message.preview = preview
    message.hasAttachments = hasAttachments
    return message
}

// MARK: - FTS expression

struct FTSExpressionTests {
    private func match(_ text: String) -> String? {
        FTSExpression.match(for: SearchQueryParser.parse(text))
    }

    @Test func lastFreeTermIsAPrefix() {
        #expect(match("hello wor") == #""hello" AND "wor"*"#)
        #expect(match("Mül") == #""Mül"*"#)
        #expect(match("\"exact phrase\"") == #""exact phrase""#)
        #expect(match("first \"exact phrase\"") == #""first" AND "exact phrase""#)
    }

    @Test func operatorValuesFilterTheirColumn() {
        #expect(match("from:anna subject:\"q4 plan\" to:bob budget")
            == #""budget"* AND subject : "q4 plan" AND senders : "anna"* AND recipients : "bob"*"#)
        #expect(match("is:unread has:attachment") == nil)
    }

    @Test func userInputIsNeverFTSSyntax() {
        #expect(FTSExpression.phrase("a\"b", prefix: false) == #""a""b""#)
        #expect(match("NEAR(a b) OR NOT x*") == #""NEAR(a" AND "b)" AND "OR" AND "NOT" AND "x*"*"#)
        // Nothing the tokenizer reads as a word: no phrase at all.
        #expect(match("- @ ! \"\"") == nil)
    }

    @Test func statementNeedsSomethingToMatchAndAValidScope() {
        #expect(SearchStatement(query: SearchQueryParser.parse(""), scope: .allMail, limit: 10, calendar: utc) == nil)
        #expect(SearchStatement(query: SearchQueryParser.parse("@"), scope: .allMail, limit: 10, calendar: utc) == nil)
        #expect(SearchStatement(query: SearchQueryParser.parse("x"), scope: .folder("nonsense"), limit: 10, calendar: utc) == nil)
        #expect(SearchStatement(query: SearchQueryParser.parse("is:unread"), scope: .allMail, limit: 10, calendar: utc) != nil)
    }
}

// MARK: - Index and local search

@Suite(.timeLimit(.minutes(1)))
struct SearchIndexTests {
    let account = UUID()
    let other = UUID()

    @Test func diacriticsAndPrefixesMatchOnEveryKeystroke() async throws {
        try await withTemporaryStore { store in
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                summary(account, "INBOX", uid: 1, subject: "Lunch", from: EmailAddress(name: "Anna Müller", address: "anna@example.test")),
                summary(account, "INBOX", uid: 2, subject: "Résumé attached"),
                summary(account, "INBOX", uid: 3, subject: "Unrelated"),
            ])
            for typed in ["M", "Mü", "Mül", "Müll", "Mülle", "Müller", "mul", "MULLER", "muller"] {
                #expect(try await hitUIDs(store, typed).contains(1), "\(typed)")
            }
            #expect(try await hitUIDs(store, "Müllerin").isEmpty)
            #expect(try await hitUIDs(store, "resume") == [2])
            #expect(try await hitUIDs(store, "RÉSU") == [2])
            // Addresses split into words: the local part and the domain are found.
            #expect(try await hitUIDs(store, "anna@exa") == [1])
            // Only the last word is a prefix.
            #expect(try await hitUIDs(store, "Lun anna").isEmpty)
            #expect(try await hitUIDs(store, "Lunch ann") == [1])
        }
    }

    @Test func rankingPrefersSubjectThenNewer() async throws {
        try await withTemporaryStore { store in
            let base = Date(timeIntervalSince1970: 1_800_000_000)
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                summary(account, "INBOX", uid: 1, subject: "Budget review", date: base, preview: "Numbers inside"),
                summary(account, "INBOX", uid: 2, subject: "Notes A", date: base.addingTimeInterval(200), preview: "About the budget"),
                summary(account, "INBOX", uid: 3, subject: "Notes B", date: base.addingTimeInterval(100), preview: "About the budget"),
                summary(account, "INBOX", uid: 4, subject: "Notes C", date: base.addingTimeInterval(300), preview: "Nothing here"),
            ])
            #expect(try await hitUIDs(store, "budget") == [1, 2, 3])
            #expect(try await hits(store, "budget", limit: 2).map(\.uid) == [1, 2])
            // Filters only (no text): newest first.
            #expect(try await hitUIDs(store, "is:unread") == [4, 2, 3, 1])
        }
    }

    @Test func scopesAndCopiesInSeveralFolders() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(account, "INBOX", role: .inbox)
            let allMail = makeFolder(account, "[Gmail]/All Mail", role: .all)
            let otherInbox = makeFolder(other, "Inbox", role: .inbox)
            // UID 1 in INBOX and All Mail share a Message-ID: one message with two labels.
            try await seed(store, folders: [inbox, allMail, otherInbox], summaries: [
                summary(account, "INBOX", uid: 1, subject: "Travel plans", messageID: "plans@example.test"),
                summary(account, "[Gmail]/All Mail", uid: 1, subject: "Travel plans", messageID: "plans@example.test"),
                summary(account, "[Gmail]/All Mail", uid: 2, subject: "Travel receipts"),
                summary(other, "Inbox", uid: 1, subject: "Travel plans", messageID: "plans@example.test"),
            ])
            let unified = try await hits(store, "travel", scope: .role(.inbox))
            #expect(Set(unified.map(\.id)) == ["\(account.uuidString)|INBOX|1|1", "\(other.uuidString)|Inbox|1|1"])
            #expect(try await hits(store, "travel", scope: .folder(allMail.id)).map(\.uid).sorted() == [1, 2])
            #expect(try await hits(store, "travel", scope: .folder(otherInbox.id)).map(\.accountID) == [other])
            let everything = try await hits(store, "travel")
            #expect(everything.count == 3)
            #expect(Set(everything.map(\.accountID)) == [account, other])
        }
    }

    @Test func operatorsFilter() async throws {
        try await withTemporaryStore { store in
            let day = 86_400.0
            let base = try #require(utc.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 12)))
            var toBob = summary(account, "INBOX", uid: 3, subject: "Report draft", date: base.addingTimeInterval(2 * day))
            toBob.cc = [EmailAddress(name: "Bob Stone", address: "bob@example.test")]
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                summary(account, "INBOX", uid: 1, subject: "Report final", from: EmailAddress(name: "Anna", address: "anna@example.test"),
                        date: base, flags: [.seen, .flagged], hasAttachments: true),
                summary(account, "INBOX", uid: 2, subject: "Lunch", from: EmailAddress(name: "Carl", address: "carl@example.test"),
                        date: base.addingTimeInterval(day), preview: "the report is late", flags: .seen),
                toBob,
            ])
            #expect(try await hitUIDs(store, "report from:anna") == [1])
            #expect(try await hitUIDs(store, "from:car") == [2])
            #expect(try await hitUIDs(store, "to:bob") == [3])
            #expect(try await hitUIDs(store, "to:\"bob stone\"") == [3])
            #expect(try await hitUIDs(store, "subject:report").sorted() == [1, 3])
            #expect(try await hitUIDs(store, "report has:attachment") == [1])
            #expect(try await hitUIDs(store, "report is:unread") == [3])
            #expect(try await hitUIDs(store, "is:flagged") == [1])
            #expect(try await hitUIDs(store, "before:2026-11-11") == [1])
            #expect(try await hitUIDs(store, "after:2026-11-11") == [3, 2])
            #expect(try await hitUIDs(store, "after:2026-11-11 before:2026-11-12") == [2])
            // A half-typed operator filters nothing.
            #expect(try await hitUIDs(store, "lunch is:").contains(2))
        }
    }

    @Test func hostileInputRunsAsPlainWords() async throws {
        try await withTemporaryStore { store in
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [
                summary(account, "INBOX", uid: 1, subject: "and or not near"),
            ])
            #expect(try await hitUIDs(store, "AND OR NOT NEAR") == [1])
            for text in ["\"", "\"\"\"", "*", "a\"b", "NEAR(", "subject:\"", "x' OR 1=1 --", "^", "{subject}:x", "(", ")"] {
                _ = try await hits(store, text)
            }
        }
    }

    // MARK: Kept in step

    @Test func indexFollowsUpsertsPreviewsAndBodies() async throws {
        try await withTemporaryStore { store in
            let first = summary(account, "INBOX", uid: 1, subject: "Original subject")
            try await seed(store, folders: [makeFolder(account, "INBOX", role: .inbox)], summaries: [first])
            #expect(try await hitUIDs(store, "original") == [1])

            var changed = first
            changed.subject = "Renamed"
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [changed])
            #expect(try await hitUIDs(store, "original").isEmpty)
            #expect(try await hitUIDs(store, "renamed") == [1])

            try await store.applySync(
                accountID: account, path: "INBOX", uidValidity: 1,
                upserting: [summary(account, "INBOX", uid: 2, subject: "Second"), summary(account, "INBOX", uid: 3, subject: "Third")])
            try await store.storePreviews(accountID: account, path: "INBOX", uidValidity: 1, [2: "kangaroo sighting"])
            #expect(try await hitUIDs(store, "kangaroo") == [2])
            try await store.storePreview("platypus spotted", for: summary(account, "INBOX", uid: 3, subject: "Third"))
            #expect(try await hitUIDs(store, "platypus") == [3])

            try await store.storeRawBody(rawMessage(subject: "Renamed", body: "The wombat burrow"), for: changed)
            #expect(try await hitUIDs(store, "wombat") == [1])
            let htmlRaw = Data("""
                Subject: Third\r
                Content-Type: text/html; charset=utf-8\r
                \r
                <html><head><style>.echidna{}</style></head><body><p>Quokka &amp; friends</p></body></html>\r

                """.utf8)
            try await store.storeRawBody(htmlRaw, for: summary(account, "INBOX", uid: 3, subject: "Third"))
            #expect(try await hitUIDs(store, "quokka") == [3])
            #expect(try await hitUIDs(store, "echidna").isEmpty)

            // A flag change (and a re-fetched summary) keeps the body in the index.
            var flagged = changed
            flagged.flags = .flagged
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [flagged])
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [], updatingFlags: [1: .seen])
            #expect(try await hitUIDs(store, "wombat") == [1])

            // A body for a row that is gone indexes nothing.
            try await store.storeRawBody(rawMessage(subject: "x", body: "dingo"), for: summary(account, "INBOX", uid: 99, subject: "x"))
            #expect(try await hitUIDs(store, "dingo").isEmpty)
            let (index, messages) = try await counts(store)
            #expect(index == messages)
        }
    }

    @Test func everyDeletePathRemovesIndexRows() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(account, "INBOX", role: .inbox)
            let work = makeFolder(account, "Work")
            let elsewhere = makeFolder(other, "INBOX", role: .inbox)
            try await seed(store, folders: [inbox, work, elsewhere], summaries:
                (1...4).map { summary(account, "INBOX", uid: $0, subject: "Alpha \($0)") }
                + (1...2).map { summary(account, "Work", uid: $0, subject: "Alpha work \($0)") }
                + [summary(other, "INBOX", uid: 1, subject: "Alpha other")])
            #expect(try await hits(store, "alpha").count == 7)

            // Explicit delete in a sync.
            try await store.applySync(accountID: account, path: "INBOX", uidValidity: 1, upserting: [], deletingUIDs: [4])
            #expect(try await hitUIDs(store, "alpha", scope: .folder(inbox.id)).sorted() == [1, 2, 3])

            // Optimistic removal, undone on failure (body indexed again), finished on success.
            try await store.storeRawBody(rawMessage(subject: "Alpha 3", body: "secret marmot"), for: summary(account, "INBOX", uid: 3, subject: "Alpha 3"))
            let removed = try await store.beginRemoval(of: [summary(account, "INBOX", uid: 3, subject: "Alpha 3")])
            #expect(try await hitUIDs(store, "marmot").isEmpty)
            try await store.finishRemoval(removed, succeeded: false)
            #expect(try await hitUIDs(store, "alpha", scope: .folder(inbox.id)).sorted() == [1, 2, 3])
            #expect(try await store.indexMissingBodies() == 1)
            #expect(try await hitUIDs(store, "marmot") == [3])
            #expect(try await store.indexMissingBodies() == 0)
            let gone = try await store.beginRemoval(of: [summary(account, "INBOX", uid: 3, subject: "Alpha 3")])
            try await store.finishRemoval(gone, succeeded: true)
            #expect(try await hitUIDs(store, "marmot").isEmpty)

            // A folder gone from the server: the foreign key's cascade.
            try await store.replaceFolders(accountID: account, with: [inbox])
            #expect(try await hitUIDs(store, "work").isEmpty)

            // UIDVALIDITY changed: the folder's rows are dropped.
            _ = try await store.beginFolderSync(
                accountID: account, path: "INBOX",
                status: FolderStatus(uidValidity: 2, uidNext: 10, messageCount: 0, unseenCount: 0))
            #expect(try await hitUIDs(store, "alpha") == [1])

            // A removed account.
            try await store.purgeAccount(other)
            #expect(try await hitUIDs(store, "alpha").isEmpty)
            let (index, messages) = try await counts(store)
            #expect(index == 0)
            #expect(messages == 0)
        }
    }

    @Test func migrationBackfillsRowsAndDownloadedBodies() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "macal-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bodies = directory.appending(path: "bodies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bodies, withIntermediateDirectories: true)
        try rawMessage(subject: "Old", body: "Ein Gruß aus Köln").write(to: bodies.appending(path: "old.eml"))
        do {
            let queue = try DatabaseQueue(path: directory.appending(path: "mail.sqlite").path(percentEncoded: false))
            try MailStore.migrator.migrate(queue, upTo: "v4")
            try await queue.write { db in
                try db.execute(sql: """
                    INSERT INTO folder (accountID, path, displayName, role, isSelectable, uidValidity) VALUES (?, 'INBOX', 'Inbox', 'inbox', 1, 1);
                    INSERT INTO message (accountID, folderPath, uidValidity, uid, subject, fromJSON, toJSON, ccJSON, date, flags, size, hasAttachments, bodyFile, preview)
                    VALUES (?, 'INBOX', 1, 7, 'Quarterly numbers', '[{"name":"Jörg Weiß","address":"joerg@example.test"}]',
                        '[{"address":"me@example.test"}]', '[{"name":"Zoë","address":"zoe@example.test"}]', 0, 0, 10, 0, 'old.eml', 'see attached spreadsheet');
                    INSERT INTO message (accountID, folderPath, uidValidity, uid, subject, fromJSON, toJSON, ccJSON, date, flags, size, hasAttachments)
                    VALUES (?, 'INBOX', 1, 8, 'Without body', '[]', '[]', '[]', 0, 0, 10, 0);
                    """, arguments: [account.uuidString, account.uuidString, account.uuidString])
            }
        }

        let store = try MailStore(directory: directory)
        #expect(try await hitUIDs(store, "quarterly") == [7])
        #expect(try await hitUIDs(store, "jorg wei") == [7])
        #expect(try await hitUIDs(store, "joerg") == [7])
        #expect(try await hitUIDs(store, "to:zoe") == [7])
        #expect(try await hitUIDs(store, "spreadsheet") == [7])
        #expect(try await hitUIDs(store, "koln") == [7])
        #expect(try await hitUIDs(store, "without") == [8])
        #expect(try await store.indexMissingBodies() == 0)
        let (index, messages) = try await counts(store)
        #expect(index == 2)
        #expect(messages == 2)
    }

    @Test func libraryStreamFollowsChanges() async throws {
        try await withTemporaryStore { store in
            let inbox = makeFolder(account, "INBOX", role: .inbox)
            try await seed(store, folders: [inbox], summaries: [summary(account, "INBOX", uid: 1, subject: "Gecko notes")])
            let library = GRDBMailLibrary(
                store: store, accounts: InMemoryAccountRepository(),
                sessionPool: MailSessionPool(
                    sessionFactory: FakeIMAPServer(), credentials: DefaultCredentialProvider(store: InMemoryCredentialStore())))

            #expect(await firstValue(of: library.search(SearchQuery("  ", scope: .allMail), limit: 10)) { _ in true } == [])
            var results = library.search(SearchQuery("gecko", scope: .role(.inbox)), limit: 10).makeAsyncIterator()
            #expect(await results.next()?.map(\.uid) == [1])
            try await store.applySync(
                accountID: account, path: "INBOX", uidValidity: 1,
                upserting: [summary(account, "INBOX", uid: 2, subject: "More gecko notes")])
            #expect(await results.next()?.map(\.uid).sorted() == [1, 2])
        }
    }
}

// MARK: - Server search

@Suite(.timeLimit(.minutes(1)))
struct ServerSearchTests {
    let plain = makeAccount("plain")
    let gmail = MailAccount(
        displayName: "gmail", emailAddress: "g@example.test", username: "g@example.test", auth: .password,
        imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls))

    private func withLibrary(
        _ body: (MailStore, FakeIMAPServer, DefaultMailSyncEngine, GRDBMailLibrary) async throws -> Void
    ) async throws {
        try await withTemporaryStore { store in
            let server = FakeIMAPServer()
            let repository = InMemoryAccountRepository([plain, gmail])
            let credentials = DefaultCredentialProvider(store: InMemoryCredentialStore([
                plain.id: .password("p"), gmail.id: .password("g"),
            ]))
            let engine = DefaultMailSyncEngine(
                accounts: repository, credentials: credentials, sessionFactory: server, store: store, pageSize: 5)
            let library = GRDBMailLibrary(store: store, accounts: repository, sessionPool: engine.sessionPool)
            try await body(store, server, engine, library)
            await engine.stop()
        }
    }

    @Test func uncachedHitsAreFetchedCachedAndFoundLocallyNextTime() async throws {
        try await withLibrary { store, server, engine, library in
            server.addFolder(makeFolder(plain.id, "INBOX", role: .inbox))
            server.addFolder(makeFolder(plain.id, "Archive", role: .archive))
            // Read, so nothing is cached below the window.
            server.addMessages(plain.id, "INBOX", count: 30, flags: .seen)
            server.addMessages(plain.id, "Archive", count: 3, flags: .seen)
            for uid: UInt32 in [2, 4, 28] { server.setSubject(plain.id, "INBOX", uid: uid, "Quarterly report \(uid)") }
            server.setSubject(plain.id, "Archive", uid: 1, "Quarterly archive")
            await engine.syncNow(accountID: plain.id)
            // The window holds UIDs 26…30: 2 and 4 are only on the server.
            #expect(try await hitUIDs(store, "quarterly", scope: .role(.inbox)) == [28])

            let found = try await library.searchServer(SearchQuery("quarterly", scope: .role(.inbox)), limit: 50)
            #expect(found.map(\.uid) == [28, 4, 2])
            #expect(found.allSatisfy { $0.folderPath == "INBOX" })
            let requests = server.state.withLock { $0.searchRequests }
            #expect(requests.map(\.1) == ["INBOX"])
            #expect(requests.first?.2 == [.text("quarterly")])
            // Their previews were fetched with them.
            #expect(found.first { $0.uid == 2 }?.preview == "Preview 2")

            #expect(try await hitUIDs(store, "quarterly", scope: .role(.inbox)).sorted() == [2, 4, 28])
            // The window did not move: the next sync still pages from its bound.
            let folder = try #require(await store.folder(accountID: plain.id, path: "INBOX"))
            #expect(folder.lowestSyncedUID == 26)

            // A limit keeps the newest hits.
            #expect(try await library.searchServer(SearchQuery("quarterly", scope: .role(.inbox)), limit: 2).map(\.uid) == [28, 4])
            // All mail on a non-Gmail account: every folder but Trash and Junk.
            let everywhere = try await library.searchServer(SearchQuery("quarterly", scope: .allMail), limit: 50)
            #expect(Set(everywhere.map(\.folderPath)) == ["INBOX", "Archive"])
        }
    }

    @Test func operatorsBecomeIMAPCriteriaAndAttachmentsFilterLocally() async throws {
        try await withLibrary { _, server, engine, library in
            let inbox = makeFolder(plain.id, "INBOX", role: .inbox)
            server.addFolder(inbox)
            server.addMessages(plain.id, "INBOX", count: 2)
            await engine.syncNow(accountID: plain.id)
            _ = try await library.searchServer(
                SearchQuery("from:anna to:\"Bob S\" subject:plan is:unread is:flagged before:2026-12-01 after:2026-11-01 budget", scope: .folder(inbox.id)),
                limit: 10)
            let criteria = try #require(server.state.withLock { $0.searchRequests.last?.2 })
            #expect(criteria == [
                .text("budget"), .from("anna"), .to("Bob S"), .subject("plan"), .unseen, .flagged,
                .before(SearchDay(year: 2026, month: 12, day: 1)), .since(SearchDay(year: 2026, month: 11, day: 1)),
            ])
            // Nothing IMAP can search for: no command.
            let before = server.state.withLock { $0.searchRequests.count }
            #expect(try await library.searchServer(SearchQuery("has:attachment", scope: .folder(inbox.id)), limit: 10).isEmpty)
            #expect(server.state.withLock { $0.searchRequests.count } == before)
            #expect(try await library.searchServer(SearchQuery("", scope: .allMail), limit: 10).isEmpty)
        }
    }

    @Test func gmailUsesRawSearchOnAllMail() async throws {
        try await withLibrary { store, server, engine, library in
            server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            server.addFolder(makeFolder(gmail.id, "[Gmail]/All Mail", role: .all))
            server.addFolder(makeFolder(gmail.id, "[Gmail]/Trash", role: .trash))
            server.addMessages(gmail.id, "[Gmail]/All Mail", count: 20)
            server.setSubject(gmail.id, "[Gmail]/All Mail", uid: 3, "Flight to Lisbon")
            await engine.syncNow(accountID: gmail.id)

            let found = try await library.searchServer(SearchQuery("lisbon from:\"TAP Air\" is:flagged", scope: .allMail), limit: 10)
            let request = try #require(server.state.withLock { $0.searchRequests.last })
            #expect(request.1 == "[Gmail]/All Mail")
            #expect(request.2 == [.gmailRaw(#"lisbon from:"TAP Air" is:starred"#)])
            #expect(found.isEmpty)

            let lisbon = try await library.searchServer(SearchQuery("lisbon", scope: .allMail), limit: 10)
            #expect(lisbon.map(\.uid) == [3])
            #expect(try await hitUIDs(store, "lisbon") == [3])
            // A folder scope searches that folder.
            _ = try await library.searchServer(SearchQuery("lisbon", scope: .role(.inbox)), limit: 10)
            #expect(server.state.withLock { $0.searchRequests.last?.1 } == "INBOX")
        }
    }

    @Test func aRefusedFolderDoesNotHideOtherHits() async throws {
        try await withLibrary { _, server, engine, library in
            server.addFolder(makeFolder(plain.id, "INBOX", role: .inbox))
            server.addFolder(makeFolder(gmail.id, "INBOX", role: .inbox))
            server.addMessages(plain.id, "INBOX", count: 2)
            server.addMessages(gmail.id, "INBOX", count: 2)
            server.setSubject(plain.id, "INBOX", uid: 1, "Kiwi")
            server.setSubject(gmail.id, "INBOX", uid: 2, "Kiwi")
            await engine.syncNow(accountID: nil)
            server.state.withLock { $0.refusedSearchFolders = ["INBOX"] }
            #expect(try await library.searchServer(SearchQuery("kiwi", scope: .role(.inbox)), limit: 10).isEmpty)
            server.state.withLock { $0.refusedSearchFolders = [] }
            server.reject(gmail.id)
            await engine.sessionPool.remove(accountID: gmail.id)
            let found = try await library.searchServer(SearchQuery("kiwi", scope: .role(.inbox)), limit: 10)
            #expect(found.map(\.accountID) == [plain.id])
        }
    }

    @Test func folderPathsPerScope() {
        let folders = [
            makeFolder(plain.id, "INBOX", role: .inbox), makeFolder(plain.id, "Sent", role: .sent),
            makeFolder(plain.id, "Trash", role: .trash), makeFolder(plain.id, "Junk", role: .junk),
            makeFolder(plain.id, "Projects", selectable: false), makeFolder(plain.id, "Projects/A"),
        ]
        #expect(ServerSearcher.folderPaths(for: .allMail, account: plain, folders: folders) == ["INBOX", "Sent", "Projects/A"])
        #expect(ServerSearcher.folderPaths(for: .role(.sent), account: plain, folders: folders) == ["Sent"])
        #expect(ServerSearcher.folderPaths(for: .folder(folders[5].id), account: plain, folders: folders) == ["Projects/A"])
        #expect(ServerSearcher.folderPaths(for: .folder(folders[5].id), account: gmail, folders: folders).isEmpty)
        #expect(ServerSearcher.folderPaths(for: .folder(folders[4].id), account: plain, folders: folders).isEmpty)
    }
}

// MARK: - Background bodies

@Suite(.timeLimit(.minutes(1)))
struct BodyPrefetchTests {
    let account = makeAccount("bodies")

    private func withEngine(
        network: FixedNetwork, _ body: (MailStore, FakeIMAPServer, DefaultMailSyncEngine) async throws -> Void
    ) async throws {
        try await withTemporaryStore { store in
            let server = FakeIMAPServer()
            let repository = InMemoryAccountRepository([account])
            let engine = DefaultMailSyncEngine(
                accounts: repository,
                credentials: DefaultCredentialProvider(store: InMemoryCredentialStore([account.id: .password("x")])),
                sessionFactory: server, store: store, pageSize: 3, networkConditions: network)
            try await body(store, server, engine)
            await engine.stop()
        }
    }

    @Test func downloadsAndIndexesTheWindowOnly() async throws {
        try await withEngine(network: FixedNetwork(allowsBackgroundDownloads: true)) { store, server, engine throws in
            server.addFolder(makeFolder(account.id, "INBOX", role: .inbox))
            server.addFolder(makeFolder(account.id, "Sent", role: .sent))
            // UIDs 1…6 read, so nothing is cached below the window of 4…6.
            server.addMessages(account.id, "INBOX", count: 6, flags: .seen)
            server.addMessages(account.id, "Sent", count: 1, flags: .seen)
            for uid: UInt32 in 1...6 {
                server.setRaw(account.id, "INBOX", uid: uid, rawMessage(subject: "Message \(uid)", body: "capybara\(uid) text"))
            }
            server.setRaw(account.id, "Sent", uid: 1, rawMessage(subject: "Sent", body: "tapir"))
            await engine.syncNow(accountID: account.id)
            await engine.waitForBodyPrefetch(accountID: account.id)

            let fetched = server.state.withLock { $0.rawFetches.map { "\($0.1)/\($0.2)" } }
            #expect(fetched == ["INBOX/6", "INBOX/5", "INBOX/4", "Sent/1"])
            #expect(try await hitUIDs(store, "capybara5") == [5])
            #expect(try await hitUIDs(store, "tapir") == [1])
            #expect(try await hitUIDs(store, "capybara2").isEmpty)

            // The next round downloads nothing again.
            await engine.syncNow(accountID: account.id)
            await engine.waitForBodyPrefetch(accountID: account.id)
            #expect(server.state.withLock { $0.rawFetches.count } == 4)
        }
    }

    @Test func skipsGoneMessagesAndStopsOnAnExpensiveNetwork() async throws {
        try await withEngine(network: FixedNetwork(allowsBackgroundDownloads: false)) { _, server, engine in
            server.addFolder(makeFolder(account.id, "INBOX", role: .inbox))
            server.addMessages(account.id, "INBOX", count: 2, raw: rawMessage(subject: "x", body: "y"), flags: .seen)
            await engine.syncNow(accountID: account.id)
            await engine.waitForBodyPrefetch(accountID: account.id)
            #expect(server.state.withLock { $0.rawFetchCount } == 0)
        }
        try await withEngine(network: FixedNetwork(allowsBackgroundDownloads: true)) { store, server, engine throws in
            server.addFolder(makeFolder(account.id, "INBOX", role: .inbox))
            server.addMessages(account.id, "INBOX", count: 3, flags: .seen)
            // UID 2 has no raw message on the server: refused, skipped.
            server.setRaw(account.id, "INBOX", uid: 1, rawMessage(subject: "x", body: "lemur"))
            server.setRaw(account.id, "INBOX", uid: 3, rawMessage(subject: "x", body: "okapi"))
            await engine.syncNow(accountID: account.id)
            await engine.waitForBodyPrefetch(accountID: account.id)
            #expect(try await hitUIDs(store, "lemur") == [1])
            #expect(try await hitUIDs(store, "okapi") == [3])
        }
    }
}
