import Foundation
import MacalCore
import Synchronization
import Testing
@testable import MacalAuth

/// In-memory `CredentialStore` for provider tests.
final class MemoryCredentialStore: CredentialStore {
    private let items = Mutex<[UUID: Credential]>([:])
    private let saves = Mutex(0)

    var saveCount: Int { saves.withLock { $0 } }

    func credential(for accountID: UUID) throws -> Credential? { items.withLock { $0[accountID] } }
    func save(_ credential: Credential, for accountID: UUID) throws {
        items.withLock { $0[accountID] = credential }
        saves.withLock { $0 += 1 }
    }
    func delete(for accountID: UUID) throws { _ = items.withLock { $0.removeValue(forKey: accountID) } }
}

private func makeAccount(auth: AuthMethod = .microsoftOAuth) -> MailAccount {
    MailAccount(
        displayName: "Test", emailAddress: "me@outlook.com", username: "me@outlook.com", auth: auth,
        imap: ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp-mail.outlook.com", port: 587, security: .startTLS)
    )
}

@Suite struct CredentialProviderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func passwordPassesThrough() async throws {
        let store = MemoryCredentialStore()
        let account = makeAccount(auth: .password)
        try store.save(.password("pw"), for: account.id)
        let provider = DefaultCredentialProvider(store: store, refresher: { _ in
            Issue.record("must not refresh")
            throw CancellationError()
        })
        #expect(try await provider.validCredential(for: account) == .password("pw"))
    }

    @Test func missingCredential() async {
        let account = makeAccount()
        let provider = DefaultCredentialProvider(store: MemoryCredentialStore())
        await #expect(throws: CredentialProviderError.missingCredential(accountID: account.id)) {
            try await provider.validCredential(for: account)
        }
    }

    @Test func freshTokenIsReturnedAsIs() async throws {
        let store = MemoryCredentialStore()
        let account = makeAccount()
        let tokens = OAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: now.addingTimeInterval(301))
        try store.save(.oauth(tokens), for: account.id)
        let now = self.now
        let provider = DefaultCredentialProvider(store: store, now: { now }, refresher: { _ in
            Issue.record("must not refresh")
            throw CancellationError()
        })
        #expect(try await provider.validCredential(for: account) == .oauth(tokens))
    }

    @Test func concurrentRefreshesAreCoalesced() async throws {
        let store = MemoryCredentialStore()
        let account = makeAccount()
        try store.save(.oauth(OAuthTokens(accessToken: "old", refreshToken: "r", expiresAt: now.addingTimeInterval(120))), for: account.id)
        let calls = Mutex(0)
        let now = self.now
        let provider = DefaultCredentialProvider(store: store, now: { now }, refresher: { tokens in
            calls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(200))
            return OAuthTokens(accessToken: "new", refreshToken: tokens.refreshToken, expiresAt: now.addingTimeInterval(3600))
        })

        let results = try await withThrowingTaskGroup(of: Credential.self) { group in
            for _ in 0..<20 { group.addTask { try await provider.validCredential(for: account) } }
            return try await group.reduce(into: [Credential]()) { $0.append($1) }
        }

        let expected = Credential.oauth(OAuthTokens(accessToken: "new", refreshToken: "r", expiresAt: now.addingTimeInterval(3600)))
        #expect(calls.withLock { $0 } == 1)
        #expect(results.count == 20)
        #expect(results.allSatisfy { $0 == expected })
        #expect(try store.credential(for: account.id) == expected)

        // Later calls use the saved token without refreshing again.
        #expect(try await provider.validCredential(for: account) == expected)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func refreshesForDifferentAccountsRunSeparately() async throws {
        let store = MemoryCredentialStore()
        let first = makeAccount()
        let second = makeAccount()
        let expired = OAuthTokens(accessToken: "old", refreshToken: "r", expiresAt: now)
        try store.save(.oauth(expired), for: first.id)
        try store.save(.oauth(expired), for: second.id)
        let calls = Mutex(0)
        let now = self.now
        let provider = DefaultCredentialProvider(store: store, now: { now }, refresher: { _ in
            calls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(50))
            return OAuthTokens(accessToken: "new", refreshToken: "r", expiresAt: now.addingTimeInterval(3600))
        })
        async let a = provider.validCredential(for: first)
        async let b = provider.validCredential(for: second)
        _ = try await (a, b)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func refusedRefreshRequiresSignIn() async throws {
        let store = MemoryCredentialStore()
        let account = makeAccount()
        try store.save(.oauth(OAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: now)), for: account.id)
        let now = self.now
        let provider = DefaultCredentialProvider(store: store, now: { now }, refresher: { _ in
            throw MicrosoftOAuthError.tokenEndpoint(status: 400, error: "invalid_grant", description: nil)
        })
        do {
            _ = try await provider.validCredential(for: account)
            Issue.record("expected a failure")
        } catch let error as CredentialProviderError {
            guard case .signInRequired(let id, _) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(id == account.id)
            #expect(error.requiresSignIn)
        }
        #expect(store.saveCount == 1)
    }

    @Test func networkFailureIsTransient() async throws {
        let store = MemoryCredentialStore()
        let account = makeAccount()
        try store.save(.oauth(OAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: now)), for: account.id)
        let now = self.now
        let provider = DefaultCredentialProvider(store: store, now: { now }, refresher: { _ in
            throw MicrosoftOAuthError.network("offline")
        })
        do {
            _ = try await provider.validCredential(for: account)
            Issue.record("expected a failure")
        } catch let error as CredentialProviderError {
            #expect(!error.requiresSignIn)
        }
    }
}

/// Touches only items under a random service name, and deletes them afterwards.
@Suite struct KeychainCredentialStoreTests {
    @Test func roundTrip() throws {
        let store = KeychainCredentialStore(service: "de.timanthonyalexander.Macal.tests.\(UUID().uuidString)")
        let passwordAccount = UUID()
        let oauthAccount = UUID()
        defer {
            try? store.delete(for: passwordAccount)
            try? store.delete(for: oauthAccount)
        }

        #expect(try store.credential(for: passwordAccount) == nil)

        try store.save(.password("first"), for: passwordAccount)
        #expect(try store.credential(for: passwordAccount) == .password("first"))
        try store.save(.password("second"), for: passwordAccount)
        #expect(try store.credential(for: passwordAccount) == .password("second"))

        let tokens = OAuthTokens(accessToken: "access", refreshToken: "refresh", expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
        try store.save(.oauth(tokens), for: oauthAccount)
        #expect(try store.credential(for: oauthAccount) == .oauth(tokens))

        try store.delete(for: passwordAccount)
        #expect(try store.credential(for: passwordAccount) == nil)
        #expect(try store.credential(for: oauthAccount) == .oauth(tokens))
        try store.delete(for: passwordAccount)

        try store.delete(for: oauthAccount)
        #expect(try store.credential(for: oauthAccount) == nil)
    }
}
