import Foundation
import MacalCore

public enum CredentialProviderError: Error, Sendable, Hashable {
    /// No credential is stored for the account. Ask the user to sign in or enter the password.
    case missingCredential(accountID: UUID)
    /// The refresh token is missing or was refused. Only a new sign-in helps.
    case signInRequired(accountID: UUID, reason: String)
    /// The refresh failed for a reason that may go away (network, server error). Retry later.
    case refreshFailed(accountID: UUID, reason: String)

    /// True when the UI should ask the user to sign in again.
    public var requiresSignIn: Bool {
        switch self {
        case .missingCredential, .signInRequired: true
        case .refreshFailed: false
        }
    }
}

extension CredentialProviderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingCredential: "No password or sign-in is stored for this account."
        case .signInRequired(_, let reason): "Sign in again: \(reason)"
        case .refreshFailed(_, let reason): "Could not renew the sign-in: \(reason)"
        }
    }
}

/// Hands out valid credentials. Passwords pass through; OAuth tokens that expire within
/// `refreshMargin` are refreshed and saved, with one refresh per account at a time.
public actor DefaultCredentialProvider: CredentialProvider {
    public typealias Refresher = @Sendable (OAuthTokens) async throws -> OAuthTokens

    private let store: any CredentialStore
    private let refreshMargin: TimeInterval
    private let refresher: Refresher
    private let now: @Sendable () -> Date
    private var refreshes: [UUID: Task<OAuthTokens, any Error>] = [:]

    public init(
        store: any CredentialStore,
        refreshMargin: TimeInterval = 300,
        now: @escaping @Sendable () -> Date = { Date() },
        refresher: @escaping Refresher = { try await MicrosoftOAuth.refresh($0) }
    ) {
        self.store = store
        self.refreshMargin = refreshMargin
        self.now = now
        self.refresher = refresher
    }

    public func validCredential(for account: MailAccount) async throws -> Credential {
        let accountID = account.id
        // A refresh in flight means the stored tokens are stale; join it.
        if let running = refreshes[accountID] {
            return .oauth(try await running.value)
        }
        guard let credential = try store.credential(for: accountID) else {
            throw CredentialProviderError.missingCredential(accountID: accountID)
        }
        guard case .oauth(let tokens) = credential else { return credential }
        if tokens.expiresAt.timeIntervalSince(now()) > refreshMargin { return credential }

        let store = self.store
        let refresher = self.refresher
        let task = Task<OAuthTokens, any Error> {
            let refreshed: OAuthTokens
            do {
                refreshed = try await refresher(tokens)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as MicrosoftOAuthError where error.requiresSignIn {
                throw CredentialProviderError.signInRequired(accountID: accountID, reason: error.localizedDescription)
            } catch {
                throw CredentialProviderError.refreshFailed(accountID: accountID, reason: error.localizedDescription)
            }
            try store.save(.oauth(refreshed), for: accountID)
            return refreshed
        }
        refreshes[accountID] = task
        defer { refreshes[accountID] = nil }
        return .oauth(try await task.value)
    }
}
