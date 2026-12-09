import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import MacalSMTP
import Testing
@testable import MacalLibrary

/// Sending is only ever tested with `FakeSender`s; nothing here reaches a network.
@Suite(.timeLimit(.minutes(1)))
struct MailOutboxTests {
    struct Harness {
        let store: MailStore
        let accounts: InMemoryAccountRepository
        let provider: DefaultCredentialProvider
        let library: GRDBMailLibrary
        let readServer: FakeIMAPServer
        let writeServer: FakeWriteServer
        let pool: MailWriteSessionPool
        let smtp: FakeSender
        let graph: FakeSender
        let refresher: RecordingRefresher
        let outbox: DefaultMailOutbox

        /// A second outbox on the same store, as after an app restart.
        func freshOutbox() -> DefaultMailOutbox {
            DefaultMailOutbox(
                accounts: accounts, credentials: provider, store: store, library: library, writeSessions: pool,
                smtp: smtp, graph: graph, refresher: refresher)
        }
    }

    private func withOutbox(
        _ account: MailAccount, smtp: FakeSender = FakeSender(), graph: FakeSender = FakeSender(),
        folders: [MailFolder]? = nil, summaries: [MessageSummary] = [],
        _ body: (Harness) async throws -> Void
    ) async throws {
        try await withTemporaryStore { store in
            let folders = folders ?? [
                makeFolder(account.id, "INBOX", role: .inbox),
                makeFolder(account.id, "Sent", role: .sent),
            ]
            try await seed(store, folders: folders, summaries: summaries)
            let accounts = InMemoryAccountRepository([account])
            let provider = DefaultCredentialProvider(store: InMemoryCredentialStore([account.id: testCredential(for: account)]))
            let readServer = FakeIMAPServer()
            let library = GRDBMailLibrary(
                store: store, accounts: accounts,
                sessionPool: MailSessionPool(sessionFactory: readServer, credentials: provider))
            let writeServer = FakeWriteServer()
            let pool = MailWriteSessionPool(sessionFactory: writeServer, credentials: provider)
            let refresher = RecordingRefresher()
            let outbox = DefaultMailOutbox(
                accounts: accounts, credentials: provider, store: store, library: library, writeSessions: pool,
                smtp: smtp, graph: graph, refresher: refresher)
            try await body(Harness(
                store: store, accounts: accounts, provider: provider, library: library, readServer: readServer,
                writeServer: writeServer, pool: pool, smtp: smtp, graph: graph, refresher: refresher, outbox: outbox))
        }
    }

    func outgoing(from account: MailAccount) -> OutgoingMessage {
        OutgoingMessage(
            from: EmailAddress(name: "Me", address: account.emailAddress),
            to: [EmailAddress(name: "Alice", address: "alice@example.test")],
            cc: [EmailAddress(name: nil, address: "carol@example.test")],
            bcc: [EmailAddress(name: nil, address: "dave@example.test")],
            subject: "Hello", body: "Hi Alice"
        )
    }

    // MARK: - Transport and sent copy

    @Test func passwordAccountSendsWithSMTPAndFilesSentCopy() async throws {
        let account = makeAccount("plain")
        try await withOutbox(account) { h in
            try await h.outbox.send(outgoing(from: account), from: account.id)

            let sent = try #require(h.smtp.sent.withLock { $0 }.first)
            #expect(h.smtp.count == 1)
            #expect(h.graph.count == 0)
            #expect(sent.from == "plain@example.test")
            #expect(sent.recipients == ["alice@example.test", "carol@example.test", "dave@example.test"])
            let raw = String(decoding: sent.raw, as: UTF8.self)
            #expect(raw.contains("@example.test>\r\n"))  // Message-ID domain from the From address
            #expect(!raw.contains("dave@example.test"))  // no Bcc header

            #expect(h.writeServer.calls() == [.append(folder: "Sent", flags: [.seen])])
            #expect(h.writeServer.state.withLock { $0.appended } == [sent.raw])
            #expect(await waitUntil { h.refresher.paths(account.id) == ["Sent"] })
        }
    }

    @Test func gmailIsNotAppendedToSent() async throws {
        let account = makeGmailAccount()
        let folders = [makeFolder(account.id, "INBOX", role: .inbox), makeFolder(account.id, "[Gmail]/Sent Mail", role: .sent)]
        try await withOutbox(account, folders: folders) { h in
            try await h.outbox.send(outgoing(from: account), from: account.id)
            #expect(h.smtp.count == 1)
            #expect(h.writeServer.calls().isEmpty)
            #expect(await waitUntil { h.refresher.paths(account.id) == ["[Gmail]/Sent Mail"] })
        }
    }

    @Test func microsoftFallsBackToGraphWhenSMTPRefusesSignIn() async throws {
        let account = makeMicrosoftAccount()
        let smtp = FakeSender(failingWith: SMTPError.authenticationFailed(code: 535, message: "5.7.139 SmtpClientAuthentication is disabled"))
        try await withOutbox(account, smtp: smtp) { h in
            try await h.outbox.send(outgoing(from: account), from: account.id)
            #expect(h.smtp.count == 1)
            #expect(h.graph.count == 1)
            #expect(h.graph.sent.withLock { $0 }.first?.recipients == ["alice@example.test", "carol@example.test", "dave@example.test"])
            // Graph files the sent copy itself.
            #expect(h.writeServer.calls().isEmpty)

            // Later sends skip SMTP, also after a restart (remembered in the store).
            try await h.outbox.send(outgoing(from: account), from: account.id)
            try await h.freshOutbox().send(outgoing(from: account), from: account.id)
            #expect(h.smtp.count == 1)
            #expect(h.graph.count == 3)
            #expect(try await h.store.sendTransport(accountID: account.id) == .microsoftGraph)
        }
    }

    @Test func noFallbackAfterSMTPSignInSucceeded() async throws {
        let account = makeMicrosoftAccount()
        let smtp = FakeSender(failingWith: SMTPError.rejected(command: "DATA", code: 554, message: "rejected"))
        try await withOutbox(account, smtp: smtp) { h in
            await #expect(throws: SMTPError.rejected(command: "DATA", code: 554, message: "rejected")) {
                try await h.outbox.send(outgoing(from: account), from: account.id)
            }
            #expect(h.graph.count == 0)
            #expect(h.writeServer.calls().isEmpty)
            let transport = try await h.store.sendTransport(accountID: account.id)
            #expect(transport == nil)
        }
    }

    @Test func passwordAccountNeverUsesGraph() async throws {
        let account = makeAccount("plain")
        let smtp = FakeSender(failingWith: SMTPError.authenticationFailed(code: 535, message: "bad password"))
        try await withOutbox(account, smtp: smtp) { h in
            await #expect(throws: SMTPError.self) { try await h.outbox.send(outgoing(from: account), from: account.id) }
            #expect(h.graph.count == 0)
        }
    }

    @Test func failedSentCopyIsOnlyAWarning() async throws {
        let account = makeAccount("plain")
        try await withOutbox(account) { h in
            h.writeServer.setFailure { _, _ in IMAPError.commandFailed(command: "APPEND", message: "[OVERQUOTA] full") }
            let warnings = h.outbox.warnings.stream()

            try await h.outbox.send(outgoing(from: account), from: account.id)

            #expect(h.smtp.count == 1)
            var iterator = warnings.makeAsyncIterator()
            let warning = try #require(await iterator.next())
            #expect(warning.accountID == account.id)
            #expect(warning.subject == "Hello")
            guard case .sentCopyFailed(let reason) = warning.kind else {
                Issue.record("unexpected warning \(warning.kind)")
                return
            }
            #expect(reason.contains("OVERQUOTA"))
        }
    }

    @Test func missingSentFolderIsAWarning() async throws {
        let account = makeAccount("plain")
        try await withOutbox(account, folders: [makeFolder(account.id, "INBOX", role: .inbox)]) { h in
            let warnings = h.outbox.warnings.stream()
            try await h.outbox.send(outgoing(from: account), from: account.id)
            var iterator = warnings.makeAsyncIterator()
            #expect(await iterator.next()?.kind == .noSentFolder)
            #expect(h.writeServer.calls().isEmpty)
        }
    }

    // MARK: - Drafts

    static let originalRaw = Data("""
        From: Alice <alice@example.test>\r
        To: "Me Person" <ME@example.test>, Bob <bob@example.test>\r
        Cc: Carol <carol@example.test>\r
        Subject: Plans\r
        Message-ID: <orig@example.test>\r
        References: <older@example.test>\r
        Date: Tue, 08 Dec 2026 10:00:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Hello there\r

        """.utf8)

    static func personalAccount(senderName: String? = "Me Person", signature: String? = "Me\nexample.test") -> MailAccount {
        MailAccount(
            displayName: "Me", emailAddress: "me@example.test", username: "me@example.test", auth: .password,
            imap: ServerEndpoint(host: "imap.example.test", port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.example.test", port: 465, security: .tls),
            senderName: senderName, signature: signature
        )
    }

    @Test func draftsFromCachedRawMessage() async throws {
        let account = Self.personalAccount()
        let message = makeSummary(account.id, "INBOX", uid: 1)
        try await withOutbox(account, summaries: [message]) { h in
            try await h.store.storeRawBody(Self.originalRaw, for: message)

            let reply = try await h.outbox.draft(.reply, of: message)
            #expect(reply.from == EmailAddress(name: "Me Person", address: "me@example.test"))
            #expect(reply.to.map(\.address) == ["alice@example.test"])
            #expect(reply.cc.isEmpty)
            #expect(reply.subject == "Re: Plans")
            #expect(reply.inReplyTo == "orig@example.test")
            #expect(reply.references == ["older@example.test", "orig@example.test"])
            #expect(reply.body == "\n\n-- \nMe\nexample.test")
            #expect(reply.quoted?.text == "Hello there")
            #expect(reply.quoted?.attribution.hasSuffix("Alice wrote:") == true)
            #expect(reply.quoted?.isForward == false)

            let all = try await h.outbox.draft(.replyAll, of: message)
            #expect(all.to.map(\.address) == ["alice@example.test", "bob@example.test"])
            #expect(all.cc.map(\.address) == ["carol@example.test"])
            #expect(all.from == account.fromAddress)

            let forward = try await h.outbox.draft(.forward, of: message)
            #expect(forward.to.isEmpty)
            #expect(forward.subject == "Fwd: Plans")
            #expect(forward.body == "\n\n-- \nMe\nexample.test")
            #expect(forward.quoted?.isForward == true)
            #expect(forward.quoted?.attribution.hasPrefix("Begin forwarded message:") == true)
            #expect(forward.quoted?.text == "Hello there")

            // Served from the cache, no download.
            #expect(h.readServer.state.withLock { $0.rawFetchCount } == 0)
        }
    }

    @Test func draftWithoutSignatureHasEmptyBodyAndBareAddress() async throws {
        let account = Self.personalAccount(senderName: "  ", signature: " \n ")
        let message = makeSummary(account.id, "INBOX", uid: 1)
        try await withOutbox(account, summaries: [message]) { h in
            try await h.store.storeRawBody(Self.originalRaw, for: message)
            let reply = try await h.outbox.draft(.reply, of: message)
            #expect(reply.body == "")
            #expect(reply.from == EmailAddress(name: nil, address: "me@example.test"))
        }
    }

    @Test func sendUsesTheAccountsFromAddress() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account) { h in
            var message = outgoing(from: account)
            message.from = EmailAddress(name: "Someone Else", address: "other@example.test")
            try await h.outbox.send(message, from: account.id)
            let sent = try #require(h.smtp.sent.withLock { $0 }.first)
            #expect(sent.from == "me@example.test")
            #expect(String(decoding: sent.raw, as: UTF8.self).contains("From: Me Person <me@example.test>\r\n"))
        }
    }

    // MARK: - Saved drafts

    static func draftFolders(_ id: UUID) -> [MailFolder] {
        [
            makeFolder(id, "INBOX", role: .inbox),
            makeFolder(id, "Drafts", role: .drafts),
            makeFolder(id, "Trash", role: .trash),
        ]
    }

    @Test func saveDraftAppendsWithDraftAndSeenAndKeepsBcc() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            h.writeServer.state.withLock { $0.uidValidity["Drafts"] = 9 }
            let handle = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)

            #expect(h.writeServer.calls() == [.append(folder: "Drafts", flags: [.draft, .seen])])
            #expect(handle == DraftHandle(accountID: account.id, folderPath: "Drafts", uid: 40, uidValidity: 9, messageID: handle.messageID))
            let raw = String(decoding: try #require(h.writeServer.state.withLock { $0.appended.first }), as: UTF8.self)
            #expect(raw.contains("Message-ID: <\(handle.messageID)>\r\n"))
            #expect(raw.contains("From: Me Person <me@example.test>\r\n"))
            #expect(raw.contains("Bcc: dave@example.test\r\n"))
            #expect(h.smtp.count == 0)
            #expect(await waitUntil { h.refresher.paths(account.id) == ["Drafts"] })
        }
    }

    @Test func saveDraftWithoutDraftsFolderThrows() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account) { h in
            await #expect(throws: MailOutboxError.noDraftsFolder) {
                try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)
            }
            #expect(h.writeServer.calls().isEmpty)
        }
    }

    @Test func replacingDeletesThePreviousByUID() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            let first = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)
            let second = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: first)
            #expect(second.uid == 41)
            #expect(second.messageID != first.messageID)
            #expect(h.writeServer.calls() == [
                .append(folder: "Drafts", flags: [.draft, .seen]),
                .append(folder: "Drafts", flags: [.draft, .seen]),
                .expunge(uids: [40], folder: "Drafts"),
            ])

            try await h.outbox.deleteDraft(second)
            #expect(h.writeServer.calls().last == .expunge(uids: [41], folder: "Drafts"))
        }
    }

    @Test func staleUIDValidityFallsBackToMessageIDSearch() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            let handle = DraftHandle(accountID: account.id, folderPath: "Drafts", uid: 5, uidValidity: 3, messageID: "d1@example.test")
            h.writeServer.state.withLock { $0.searchResults["Drafts|d1@example.test"] = [17] }
            try await h.outbox.deleteDraft(handle)
            #expect(h.writeServer.calls() == [
                .search(messageID: "d1@example.test", folder: "Drafts"),
                .expunge(uids: [17], folder: "Drafts"),
            ])
        }
    }

    @Test func missingUIDSearchesAndDeletesOnlyAnExactSingleMatch() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            let handle = DraftHandle(accountID: account.id, folderPath: "Drafts", uid: nil, uidValidity: nil, messageID: "d2@example.test")

            // Not there anymore: nothing to do.
            try await h.outbox.deleteDraft(handle)
            #expect(h.writeServer.calls() == [.search(messageID: "d2@example.test", folder: "Drafts")])

            // Two matches: none is deleted, and a warning says so.
            let warnings = h.outbox.warnings.stream()
            h.writeServer.state.withLock { $0.searchResults["Drafts|d2@example.test"] = [3, 8] }
            try await h.outbox.deleteDraft(handle)
            #expect(!h.writeServer.calls().contains { if case .expunge = $0 { true } else if case .store = $0 { true } else { false } })
            var iterator = warnings.makeAsyncIterator()
            guard case .draftNotRemoved(let reason) = try #require(await iterator.next()).kind else {
                Issue.record("expected draftNotRemoved")
                return
            }
            #expect(reason.contains("2 messages"))
        }
    }

    @Test func withoutUIDPlusTheDraftIsOnlyMarkedDeleted() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            h.writeServer.state.withLock { $0.uidPlus = false }
            let handle = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)
            #expect(handle.uid == nil && handle.uidValidity == nil)
            h.writeServer.state.withLock { $0.searchResults["Drafts|\(handle.messageID)"] = [12] }
            try await h.outbox.deleteDraft(handle)
            #expect(h.writeServer.calls().suffix(2) == [
                .search(messageID: handle.messageID, folder: "Drafts"),
                .store(.add(.deleted), uids: [12], folder: "Drafts"),
            ])
            #expect(!h.writeServer.calls().contains { if case .expunge = $0 { true } else { false } })
        }
    }

    @Test func failedRemovalOfThePreviousIsAWarningAndTheNewHandleIsReturned() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            let first = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)
            h.writeServer.setFailure { _, call in
                if case .expunge = call { IMAPError.commandFailed(command: "UID EXPUNGE", message: "busy") } else { nil }
            }
            let warnings = h.outbox.warnings.stream()
            let second = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: first)
            #expect(second.uid == 41)
            var iterator = warnings.makeAsyncIterator()
            let warning = try #require(await iterator.next())
            #expect(warning.messageID == first.messageID)
            #expect(warning.subject == "Hello")
            guard case .draftNotRemoved(let reason) = warning.kind else {
                Issue.record("expected draftNotRemoved")
                return
            }
            #expect(reason.contains("busy"))
        }
    }

    @Test func handlesOutsideTheDraftsFolderAreRefused() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            let handle = DraftHandle(accountID: account.id, folderPath: "INBOX", uid: 1, uidValidity: 1, messageID: "x@example.test")
            await #expect(throws: MailOutboxError.notInDraftsFolder("INBOX")) { try await h.outbox.deleteDraft(handle) }
            #expect(h.writeServer.calls().isEmpty)
        }
    }

    @Test func gmailPurgesTheTrashCopyOfADeletedDraft() async throws {
        let account = makeGmailAccount()
        let folders = [
            makeFolder(account.id, "INBOX", role: .inbox),
            makeFolder(account.id, "[Gmail]/Drafts", role: .drafts),
            makeFolder(account.id, "[Gmail]/Trash", role: .trash),
        ]
        try await withOutbox(account, folders: folders) { h in
            let handle = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)
            h.writeServer.state.withLock { $0.searchResults["[Gmail]/Trash|\(handle.messageID)"] = [300] }
            try await h.outbox.deleteDraft(handle)
            #expect(h.writeServer.calls() == [
                .append(folder: "[Gmail]/Drafts", flags: [.draft, .seen]),
                .expunge(uids: [40], folder: "[Gmail]/Drafts"),
                .search(messageID: handle.messageID, folder: "[Gmail]/Trash"),
                .expunge(uids: [300], folder: "[Gmail]/Trash"),
            ])
            #expect(await waitUntil { h.refresher.paths(account.id) == ["[Gmail]/Drafts", "[Gmail]/Trash"] })
        }
    }

    @Test func nonGmailLeavesTrashAlone() async throws {
        let account = Self.personalAccount()
        try await withOutbox(account, folders: Self.draftFolders(account.id)) { h in
            let handle = try await h.outbox.saveDraft(outgoing(from: account), from: account.id, replacing: nil)
            try await h.outbox.deleteDraft(handle)
            #expect(!h.writeServer.calls().contains { $0 == .search(messageID: handle.messageID, folder: "Trash") })
        }
    }
}
