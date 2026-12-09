import Foundation
import MacalAuth
import MacalCore
import MacalIMAP
import Testing
@testable import MacalLibrary

/// One real sync against Gmail into a temporary store. Run with `MACAL_LIVE_TESTS=1`.
/// Read-only on the server: the session only uses LIST, STATUS, EXAMINE and BODY.PEEK.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
struct LiveSyncTests {
    /// The Gmail test account, from `MACAL_LIVE_GMAIL_USER`.
    static let username = ProcessInfo.processInfo.environment["MACAL_LIVE_GMAIL_USER"] ?? ""
    /// Its app password: `MACAL_LIVE_GMAIL_PASSWORD_FILE`, or the gitignored
    /// `credentials/live-gmail-app-password.txt` at the repository root.
    static let passwordFile: URL = ProcessInfo.processInfo.environment["MACAL_LIVE_GMAIL_PASSWORD_FILE"]
        .map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // MacalLibraryTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // MacalKit
            .deletingLastPathComponent()  // repository root
            .appendingPathComponent("credentials/live-gmail-app-password.txt")

    @Test(.timeLimit(.minutes(10))) func gmailSyncAndContent() async throws {
        let password = try String(contentsOf: Self.passwordFile, encoding: .utf8).filter { !$0.isWhitespace }
        let account = MailAccount(
            displayName: "Gmail live test", emailAddress: Self.username, username: Self.username, auth: .password,
            imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls)
        )
        try await withTemporaryStore { store in
            let accounts = InMemoryAccountRepository([account])
            let credentials = InMemoryCredentialStore([account.id: .password(password)])
            let engine = DefaultMailSyncEngine(
                accounts: accounts, credentials: DefaultCredentialProvider(store: credentials),
                sessionFactory: NIOIMAPSessionFactory(), store: store)
            let library = GRDBMailLibrary(store: store, accounts: accounts, sessionPool: engine.sessionPool)

            let started = ContinuousClock.now
            await engine.syncNow(accountID: account.id)
            let elapsed = ContinuousClock.now - started

            let state = await firstValue(of: engine.states()) { _ in true }?[account.id]
            #expect(isSynced(state), "state: \(String(describing: state))")

            let folders = try #require(await firstValue(of: library.folders(accountID: account.id)) { _ in true })
            let inbox = try #require(folders.first { $0.path == "INBOX" })
            #expect(inbox.role == .inbox)
            #expect(folders.first?.path == "INBOX")

            let messages = try #require(await firstValue(of: library.messages(folderID: inbox.id, limit: 50)) { _ in true })
            try #require(!messages.isEmpty, "INBOX has no cached messages")
            // The sync fetched previews for the newest messages.
            #expect(messages.prefix(10).allSatisfy { $0.preview != nil })
            print("Live sync previews: \(messages.filter { $0.preview != nil }.count) of \(messages.count) newest INBOX rows")
            let unified = try #require(await firstValue(of: library.messages(role: .inbox, limit: 50)) { _ in true })
            #expect(unified.map(\.id) == messages.map(\.id))

            let newest = try #require(messages.first)
            let content = try await library.content(of: newest)
            #expect(content.html?.isEmpty == false || content.plainText?.isEmpty == false)
            #expect(try await store.rawBody(for: newest) != nil)

            let total = try await store.messageCount(accountID: account.id)

            // A second sync reuses the session and only refreshes the cached windows.
            let again = ContinuousClock.now
            await engine.syncNow(accountID: account.id)
            let incremental = ContinuousClock.now - again
            #expect(try await store.messageCount(accountID: account.id) >= total - 5)
            #expect(await engine.sessionPool.liveSessionCount == 1)

            print("Live sync: \(folders.count) folders, \(total) messages; first sync \(elapsed), second \(incremental)")
            await engine.stop()
        }
    }
}
