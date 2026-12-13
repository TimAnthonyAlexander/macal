import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Synchronization
import Testing
@testable import MacalLibrary

@Suite(.timeLimit(.minutes(1)))
struct MailActionsTests {
    struct Harness {
        let store: MailStore
        let server: FakeWriteServer
        let refresher: RecordingRefresher
        let actions: DefaultMailActions
    }

    let account = makeAccount("plain")

    /// INBOX, Archive, Junk, Trash and Work for a plain IMAP account.
    func plainFolders(_ account: MailAccount) -> [MailFolder] {
        [
            makeFolder(account.id, "INBOX", role: .inbox),
            makeFolder(account.id, "Archive", role: .archive),
            makeFolder(account.id, "Junk", role: .junk),
            makeFolder(account.id, "Trash", role: .trash),
            makeFolder(account.id, "Work"),
        ]
    }

    func gmailFolders(_ account: MailAccount) -> [MailFolder] {
        [
            makeFolder(account.id, "INBOX", role: .inbox),
            makeFolder(account.id, "[Gmail]/All Mail", role: .all),
            makeFolder(account.id, "[Gmail]/Spam", role: .junk),
            makeFolder(account.id, "[Gmail]/Trash", role: .trash),
        ]
    }

    private func withActions(
        accounts: [MailAccount], folders: [MailFolder], summaries: [MessageSummary],
        _ body: (Harness) async throws -> Void
    ) async throws {
        try await withTemporaryStore { store in
            try await seed(store, folders: folders, summaries: summaries)
            let server = FakeWriteServer()
            let credentials = InMemoryCredentialStore(Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, testCredential(for: $0)) }))
            let pool = MailWriteSessionPool(sessionFactory: server, credentials: DefaultCredentialProvider(store: credentials))
            let refresher = RecordingRefresher()
            let actions = DefaultMailActions(
                store: store, accounts: InMemoryAccountRepository(accounts), writeSessions: pool, refresher: refresher,
                retryDelay: .milliseconds(20), maxRetryDelay: .milliseconds(40))
            try await body(Harness(store: store, server: server, refresher: refresher, actions: actions))
        }
    }

    // MARK: - Optimistic updates and rollback

    @Test func markReadUpdatesStoreBeforeServer() async throws {
        let inbox = [makeSummary(account.id, "INBOX", uid: 1), makeSummary(account.id, "INBOX", uid: 2)]
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: inbox) { h in
            try await h.store.setUnseenCount(2, accountID: account.id, path: "INBOX")
            let seenDuringServerCall = Mutex<(rows: Bool, unseen: Int?)?>(nil)
            let store = h.store
            let accountID = account.id
            h.server.setHook { _, _ in
                let rows = (try? await store.messages(accountID, "INBOX")) ?? []
                let unseen = try? await store.unseenCount(accountID, "INBOX")
                seenDuringServerCall.withLock { $0 = (rows.allSatisfy { $0.flags.contains(.seen) }, unseen) }
            }

            try await h.actions.perform(.markRead, on: inbox)

            #expect(h.server.calls() == [.store(.add(.seen), uids: [1, 2], folder: "INBOX")])
            let during = try #require(seenDuringServerCall.withLock { $0 })
            #expect(during.rows)
            #expect(during.unseen == 0)
            #expect(try await h.store.messages(account.id, "INBOX").allSatisfy { $0.flags.contains(.seen) })
            #expect(await waitUntil { h.refresher.paths(account.id) == ["INBOX"] })
        }
    }

    @Test func failedFlagChangeRollsBack() async throws {
        let inbox = [
            makeSummary(account.id, "INBOX", uid: 1),
            makeSummary(account.id, "INBOX", uid: 2, flags: [.seen]),
        ]
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: inbox) { h in
            try await h.store.setUnseenCount(1, accountID: account.id, path: "INBOX")
            h.server.setFailure { _, _ in IMAPError.commandFailed(command: "UID STORE", message: "NO") }

            await #expect(throws: IMAPError.self) { try await h.actions.perform(.markRead, on: inbox) }

            let rows = try await h.store.messages(account.id, "INBOX")
            #expect(rows.first { $0.uid == 1 }?.flags == [])
            #expect(rows.first { $0.uid == 2 }?.flags == [.seen])
            #expect(try await h.store.unseenCount(account.id, "INBOX") == 1)
            #expect(h.store.pending.withLock { $0.isEmpty })
            // The folder is synced anyway, in case the server applied part of it.
            #expect(await waitUntil { h.refresher.paths(account.id) == ["INBOX"] })
        }
    }

    @Test func moveHidesRowsAndSyncCannotBringThemBack() async throws {
        let message = makeSummary(account.id, "INBOX", uid: 7)
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: [message]) { h in
            try await h.store.storeRawBody(Data("body".utf8), for: message)
            let store = h.store
            let accountID = account.id
            let duringMove = Mutex<Int?>(nil)
            h.server.setHook { _, _ in
                // A sync that read the server just before the move upserts the message again.
                try? await store.applySync(accountID: accountID, path: "INBOX", uidValidity: 1, upserting: [message])
                let count = ((try? await store.messages(accountID, "INBOX")) ?? []).count
                duringMove.withLock { $0 = count }
            }

            try await h.actions.perform(.archive, on: [message])

            #expect(h.server.calls() == [.move(uids: [7], from: "INBOX", to: "Archive")])
            #expect(duringMove.withLock { $0 } == 0)
            #expect(try await h.store.messages(account.id, "INBOX").isEmpty)
            #expect(try h.store.bodyFileNames().isEmpty)
            #expect(h.store.pending.withLock { $0.isEmpty })
            #expect(await waitUntil { h.refresher.paths(account.id) == ["INBOX", "Archive"] })
        }
    }

    @Test func failedMoveRestoresRowsWithBodies() async throws {
        let messages = [makeSummary(account.id, "INBOX", uid: 3), makeSummary(account.id, "INBOX", uid: 4, flags: [.flagged])]
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: messages) { h in
            try await h.store.setUnseenCount(2, accountID: account.id, path: "INBOX")
            try await h.store.storeRawBody(Data("three".utf8), for: messages[0])
            h.server.setFailure { _, _ in IMAPError.commandFailed(command: "UID MOVE", message: "NO") }

            await #expect(throws: IMAPError.self) { try await h.actions.perform(.moveToJunk, on: messages) }

            let rows = try await h.store.messages(account.id, "INBOX")
            #expect(Set(rows) == Set(messages))
            #expect(try await h.store.rawBody(for: messages[0]) == Data("three".utf8))
            #expect(try await h.store.unseenCount(account.id, "INBOX") == 2)
            #expect(h.store.pending.withLock { $0.isEmpty })
        }
    }

    @Test func unreachableServerKeepsTheDeleteAndRetries() async throws {
        let message = makeSummary(account.id, "INBOX", uid: 9)
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: [message]) { h in
            let attempts = Mutex(0)
            h.server.setFailure { _, _ in
                attempts.withLock { count in
                    count += 1
                    return count <= 2 ? IMAPError.timeout("UID MOVE") : nil
                }
            }

            try await h.actions.perform(.moveToTrash, on: [message])

            // Gone at once, and a sync that still sees it on the server cannot bring it back.
            #expect(try await h.store.messages(account.id, "INBOX").isEmpty)
            let store = h.store
            try await store.applySync(accountID: account.id, path: "INBOX", uidValidity: 1, upserting: [message])
            #expect(try await store.messages(account.id, "INBOX").isEmpty)

            #expect(await waitUntil { attempts.withLock { $0 } == 3 && store.pending.withLock { $0.isEmpty } })
            #expect(h.server.calls().count == 3)
            #expect(h.server.calls().allSatisfy { $0 == .move(uids: [9], from: "INBOX", to: "Trash") })
            #expect(try await store.messages(account.id, "INBOX").isEmpty)
            #expect(await waitUntil { h.refresher.paths(account.id) == ["INBOX", "Trash"] })
        }
    }

    @Test func refusalAfterUnreachableRollsBack() async throws {
        let message = makeSummary(account.id, "INBOX", uid: 9)
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: [message]) { h in
            let attempts = Mutex(0)
            h.server.setFailure { _, _ in
                attempts.withLock { count -> (any Error)? in
                    count += 1
                    return count == 1
                        ? IMAPError.connectionClosed("gone") : IMAPError.commandFailed(command: "UID MOVE", message: "NO")
                }
            }

            try await h.actions.perform(.moveToTrash, on: [message])

            let store = h.store
            #expect(await waitUntil { store.pending.withLock { $0.isEmpty } })
            #expect(try await store.messages(account.id, "INBOX") == [message])
        }
    }

    @Test func changedUIDValidityRefusesTheWrite() async throws {
        let message = makeSummary(account.id, "INBOX", uid: 5)
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: [message]) { h in
            h.server.state.withLock { $0.uidValidity["INBOX"] = 2 }

            await #expect(throws: MailActionError.folderChanged(path: "INBOX")) {
                try await h.actions.perform(.moveToTrash, on: [message])
            }
            #expect(h.server.calls().isEmpty)
            let rows = try await h.store.messages(account.id, "INBOX")
            #expect(rows == [message])
        }
    }

    // MARK: - Grouping

    @Test func oneServerCallPerAccountAndFolder() async throws {
        let other = makeAccount("other")
        var messages: [MessageSummary] = []
        for owner in [account, other] {
            for path in ["INBOX", "Work"] {
                messages += [makeSummary(owner.id, path, uid: 10), makeSummary(owner.id, path, uid: 12)]
            }
        }
        messages.append(makeSummary(other.id, "Work", uid: 11))
        try await withActions(
            accounts: [account, other], folders: plainFolders(account) + plainFolders(other), summaries: messages
        ) { h in
            try await h.actions.perform(.flag, on: messages.shuffled())

            #expect(h.server.calls(account.id) == [
                .store(.add(.flagged), uids: [10, 12], folder: "INBOX"),
                .store(.add(.flagged), uids: [10, 12], folder: "Work"),
            ])
            #expect(h.server.calls(other.id) == [
                .store(.add(.flagged), uids: [10, 12], folder: "INBOX"),
                .store(.add(.flagged), uids: [10, 11, 12], folder: "Work"),
            ])
            #expect(h.server.state.withLock { $0.connectCount } == [account.id: 1, other.id: 1])
        }
    }

    @Test func failureInOneAccountLeavesTheOtherDone() async throws {
        let other = makeAccount("other")
        let mine = makeSummary(account.id, "INBOX", uid: 1)
        let theirs = makeSummary(other.id, "INBOX", uid: 1)
        try await withActions(
            accounts: [account, other], folders: plainFolders(account) + plainFolders(other), summaries: [mine, theirs]
        ) { h in
            let failing = account.id
            h.server.setFailure { accountID, _ in
                accountID == failing ? IMAPError.commandFailed(command: "UID MOVE", message: "NO") : nil
            }

            await #expect(throws: IMAPError.self) { try await h.actions.perform(.moveToTrash, on: [mine, theirs]) }

            #expect(h.server.calls(account.id) == [.move(uids: [1], from: "INBOX", to: "Trash")])
            #expect(h.server.calls(other.id) == [.move(uids: [1], from: "INBOX", to: "Trash")])
            let mineNow = try await h.store.messages(account.id, "INBOX")
            let theirsNow = try await h.store.messages(other.id, "INBOX")
            #expect(mineNow == [mine])
            #expect(theirsNow.isEmpty)
        }
    }

    // MARK: - Folder roles

    @Test func plainRoleResolution() {
        let folders = plainFolders(account)
        func resolve(_ action: MessageAction, from path: String) -> DefaultMailActions.Resolution {
            DefaultMailActions.resolve(action, from: path, folders: folders, isGmail: false)
        }
        #expect(resolve(.archive, from: "INBOX") == .operation(.move(to: "Archive")))
        #expect(resolve(.archive, from: "Archive") == .noOp)
        #expect(resolve(.moveToTrash, from: "INBOX") == .operation(.move(to: "Trash")))
        #expect(resolve(.moveToTrash, from: "Trash") == .operation(.expunge))
        #expect(resolve(.moveToJunk, from: "INBOX") == .operation(.move(to: "Junk")))
        #expect(resolve(.moveToJunk, from: "Junk") == .noOp)
        #expect(resolve(.moveToInbox, from: "Junk") == .operation(.move(to: "INBOX")))
        #expect(resolve(.moveToInbox, from: "INBOX") == .noOp)
        #expect(resolve(.move(toFolderPath: "Work"), from: "INBOX") == .operation(.move(to: "Work")))
        #expect(resolve(.move(toFolderPath: "Nope"), from: "INBOX") == .unavailable)
        #expect(resolve(.markRead, from: "INBOX") == .operation(.store(.add(.seen))))
        #expect(resolve(.unflag, from: "Trash") == .operation(.store(.remove(.flagged))))

        // No Archive folder, and not Gmail: no fallback to anything.
        let bare = [makeFolder(account.id, "INBOX", role: .inbox), makeFolder(account.id, "All", role: .all)]
        #expect(DefaultMailActions.resolve(.archive, from: "INBOX", folders: bare, isGmail: false) == .unavailable)
        #expect(DefaultMailActions.resolve(.moveToTrash, from: "INBOX", folders: bare, isGmail: false) == .unavailable)
    }

    @Test func gmailRoleResolution() {
        let gmail = makeGmailAccount()
        let folders = gmailFolders(gmail)
        func resolve(_ action: MessageAction, from path: String) -> DefaultMailActions.Resolution {
            DefaultMailActions.resolve(action, from: path, folders: folders, isGmail: true)
        }
        #expect(resolve(.archive, from: "INBOX") == .operation(.move(to: "[Gmail]/All Mail")))
        #expect(resolve(.archive, from: "[Gmail]/All Mail") == .noOp)
        #expect(resolve(.moveToTrash, from: "[Gmail]/All Mail") == .operation(.move(to: "[Gmail]/Trash")))
        #expect(resolve(.moveToTrash, from: "[Gmail]/Trash") == .operation(.expunge))
        #expect(resolve(.moveToInbox, from: "[Gmail]/All Mail") == .unavailable)
        #expect(resolve(.moveToJunk, from: "INBOX") == .operation(.move(to: "[Gmail]/Spam")))
        #expect(resolve(.flag, from: "[Gmail]/All Mail") == .operation(.store(.add(.flagged))))
    }

    @Test func gmailArchiveAndTrashOnTheServer() async throws {
        let gmail = makeGmailAccount()
        let inInbox = makeSummary(gmail.id, "INBOX", uid: 1)
        let inAllMail = makeSummary(gmail.id, "[Gmail]/All Mail", uid: 40)
        let inTrash = makeSummary(gmail.id, "[Gmail]/Trash", uid: 9)
        try await withActions(accounts: [gmail], folders: gmailFolders(gmail), summaries: [inInbox, inAllMail, inTrash]) { h in
            #expect(h.actions.canPerform(.archive, on: inInbox))
            #expect(!h.actions.canPerform(.archive, on: inAllMail))
            #expect(h.actions.canPerform(.moveToTrash, on: inAllMail))
            #expect(h.actions.canPerform(.markRead, on: inAllMail))

            try await h.actions.perform(.archive, on: [inInbox])
            try await h.actions.perform(.moveToTrash, on: [inAllMail])
            try await h.actions.perform(.moveToTrash, on: [inTrash])
            // Archiving from All Mail is a no-op: nothing is sent.
            try await h.actions.perform(.archive, on: [inAllMail])

            #expect(h.server.calls() == [
                .move(uids: [1], from: "INBOX", to: "[Gmail]/All Mail"),
                .move(uids: [40], from: "[Gmail]/All Mail", to: "[Gmail]/Trash"),
                .expunge(uids: [9], folder: "[Gmail]/Trash"),
            ])
            #expect(try await h.store.messages(gmail.id, "[Gmail]/Trash").isEmpty)
        }
    }

    @Test func deletingFromTrashIsPermanent() async throws {
        let trashed = [makeSummary(account.id, "Trash", uid: 2), makeSummary(account.id, "Trash", uid: 3)]
        try await withActions(accounts: [account], folders: plainFolders(account), summaries: trashed) { h in
            try await h.actions.perform(.moveToTrash, on: trashed)
            #expect(h.server.calls() == [.expunge(uids: [2, 3], folder: "Trash")])
            #expect(try await h.store.messages(account.id, "Trash").isEmpty)
            #expect(await waitUntil { h.refresher.paths(account.id) == ["Trash"] })
        }
    }

    @Test func missingFolderMakesActionUnavailable() async throws {
        let folders = [makeFolder(account.id, "INBOX", role: .inbox)]
        let message = makeSummary(account.id, "INBOX", uid: 1)
        try await withActions(accounts: [account], folders: folders, summaries: [message]) { h in
            #expect(!h.actions.canPerform(.archive, on: message))
            #expect(!h.actions.canPerform(.moveToTrash, on: message))
            #expect(!h.actions.canPerform(.moveToInbox, on: message))
            #expect(h.actions.canPerform(.markUnread, on: message))

            await #expect(throws: MailActionError.unavailable(.archive)) {
                try await h.actions.perform(.archive, on: [message])
            }
            #expect(h.server.calls().isEmpty)
            let rows = try await h.store.messages(account.id, "INBOX")
            #expect(rows == [message])
        }
    }
}
