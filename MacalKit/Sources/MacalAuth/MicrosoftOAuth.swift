import AppKit
import Foundation
import MacalCore

public struct MicrosoftSignInResult: Sendable, Hashable {
    public var tokens: OAuthTokens
    /// The signed-in mailbox (`preferred_username`, else `email` from the id_token).
    public var email: String
    /// The user's display name from the id_token, if present.
    public var displayName: String?

    public init(tokens: OAuthTokens, email: String, displayName: String?) {
        self.tokens = tokens
        self.email = email
        self.displayName = displayName
    }
}

public enum MicrosoftOAuthError: Error, Sendable, Hashable {
    /// The authorization endpoint redirected back with an error (e.g. the user declined).
    case authorizationFailed(error: String, description: String?)
    case noAuthorizationCode
    /// The token endpoint refused the request. `invalid_grant` means the user must sign in again.
    case tokenEndpoint(status: Int, error: String?, description: String?)
    /// The user has not consented to a requested scope (`consent_required`, or STS error
    /// AADSTS65001/65004). Only a new interactive sign-in can ask for it.
    case consentRequired(description: String?)
    case invalidTokenResponse
    case noEmail
    case noRefreshToken
    case timedOut
    case browserUnavailable
    case listenerFailed(String)
    case network(String)

    /// True when only a new interactive sign-in can fix this.
    public var requiresSignIn: Bool {
        switch self {
        case .noRefreshToken, .consentRequired: true
        case .tokenEndpoint(let status, _, _): (400..<500).contains(status)
        default: false
        }
    }
}

extension MicrosoftOAuthError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .authorizationFailed(let error, let description): "Microsoft sign-in failed: \(description ?? error)"
        case .noAuthorizationCode: "Microsoft sign-in returned no authorization code."
        case .tokenEndpoint(let status, let error, let description):
            "Microsoft token request failed (\(status)): \(description ?? error ?? "no details")"
        case .consentRequired:
            "Macal has not been given this permission for the Microsoft account. Sign in again to grant it."
        case .invalidTokenResponse: "Microsoft returned an unreadable token response."
        case .noEmail: "Microsoft did not return an email address for this account."
        case .noRefreshToken: "No refresh token is stored. Sign in again."
        case .timedOut: "Microsoft sign-in timed out."
        case .browserUnavailable: "Could not open the browser for Microsoft sign-in."
        case .listenerFailed(let detail): "Could not start the sign-in listener: \(detail)"
        case .network(let detail): "Network error: \(detail)"
        }
    }
}

/// Microsoft identity platform sign-in for IMAP/SMTP: authorization code flow with PKCE
/// (S256) and a loopback redirect, for a public desktop client without a secret.
///
/// The authorize request asks for consent to `scopes` plus `additionalConsentScopes`
/// (by default Graph `Mail.Send`, for sending when SMTP AUTH is disabled). The authorize leg
/// may cover several resources, but a token request must name one resource, so the code is
/// redeemed for `scopes` only (the Outlook IMAP/SMTP token) and other resources are reached
/// later with `accessToken(forScopes:refreshToken:)`.
public final class MicrosoftOAuth: Sendable {
    public static let defaultClientID = "d2a63198-a54f-4e63-839d-24033a09ae52"
    public static let defaultAuthority = URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0")!
    /// The scopes of the stored token: Outlook IMAP and SMTP, plus refresh and id_token.
    public static let defaultScopes = [
        "https://outlook.office.com/IMAP.AccessAsUser.All",
        "https://outlook.office.com/SMTP.Send",
        "offline_access", "openid", "profile", "email",
    ]
    /// Delegated Microsoft Graph permission for `POST /me/sendMail`.
    public static let graphMailSendScope = "https://graph.microsoft.com/Mail.Send"
    /// Asked for at sign-in, redeemed later from the refresh token.
    public static let defaultAdditionalConsentScopes = [graphMailSendScope]

    public let clientID: String
    public let authority: URL
    /// Scopes of the token the sign-in returns and `refreshTokens` renews. One resource only.
    public let scopes: [String]
    /// Scopes of other resources the user consents to at sign-in, without a token for them.
    public let additionalConsentScopes: [String]
    /// How long to wait for the browser redirect.
    public let timeout: Duration
    private let transport: any HTTPTransport
    private let openURL: @Sendable (URL) async -> Bool
    private let now: @Sendable () -> Date

    public init(
        clientID: String = MicrosoftOAuth.defaultClientID,
        authority: URL = MicrosoftOAuth.defaultAuthority,
        scopes: [String] = MicrosoftOAuth.defaultScopes,
        additionalConsentScopes: [String] = MicrosoftOAuth.defaultAdditionalConsentScopes,
        timeout: Duration = .seconds(300),
        transport: any HTTPTransport = URLSession.shared,
        openURL: @escaping @Sendable (URL) async -> Bool = { url in await MainActor.run { NSWorkspace.shared.open(url) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.clientID = clientID
        self.authority = authority
        self.scopes = scopes
        self.additionalConsentScopes = additionalConsentScopes
        self.timeout = timeout
        self.transport = transport
        self.openURL = openURL
        self.now = now
    }

    /// Opens the browser for sign-in and waits for the redirect. Cancel the calling task to
    /// abort; times out after `timeout`.
    public func signIn() async throws -> MicrosoftSignInResult {
        let verifier = OAuthSupport.makeCodeVerifier()
        let state = OAuthSupport.randomURLSafe(byteCount: 16)
        let listener = LoopbackRedirectListener(expectedState: state)
        let port = try await listener.start()
        defer { listener.stop() }
        let redirectURI = "http://localhost:\(port)"

        let timeout = self.timeout
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                listener.fail(MicrosoftOAuthError.timedOut)
            } catch {}
        }
        defer { timeoutTask.cancel() }

        let url = authorizeURL(redirectURI: redirectURI, state: state, codeChallenge: OAuthSupport.codeChallenge(for: verifier))
        guard await openURL(url) else { throw MicrosoftOAuthError.browserUnavailable }

        let query = try await listener.waitForRedirect()
        if let error = query["error"] {
            throw MicrosoftOAuthError.authorizationFailed(error: error, description: query["error_description"])
        }
        guard let code = query["code"], !code.isEmpty else { throw MicrosoftOAuthError.noAuthorizationCode }

        let response = try await requestTokens([
            "client_id": clientID,
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
            "scope": scopes.joined(separator: " "),
        ])
        let tokens = try makeTokens(from: response, previousRefreshToken: nil)
        let claims = response.idToken.flatMap(OAuthSupport.jwtClaims)
        guard let email = [claims?.preferredUsername, claims?.email].compactMap({ $0 }).first(where: { $0.contains("@") }) else {
            throw MicrosoftOAuthError.noEmail
        }
        return MicrosoftSignInResult(tokens: tokens, email: email, displayName: claims?.name)
    }

    /// Exchanges the refresh token for new tokens with the default client settings.
    public static func refresh(_ tokens: OAuthTokens) async throws -> OAuthTokens {
        try await MicrosoftOAuth().refreshTokens(tokens)
    }

    /// Exchanges the refresh token for new tokens. Keeps the old refresh token if the
    /// response has none.
    public func refreshTokens(_ tokens: OAuthTokens) async throws -> OAuthTokens {
        guard let refreshToken = tokens.refreshToken else { throw MicrosoftOAuthError.noRefreshToken }
        return try await accessToken(forScopes: scopes, refreshToken: refreshToken)
    }

    /// Redeems a refresh token for an access token for `scopes`, which must belong to one
    /// resource (e.g. `[graphMailSendScope, "offline_access"]`) the user consented to at
    /// sign-in. The result's `refreshToken` is the rotated one when Microsoft returned a new
    /// one, else `refreshToken`; the caller must persist it in place of the old one.
    /// Throws `.consentRequired` when the user never granted a scope.
    public func accessToken(forScopes scopes: [String], refreshToken: String) async throws -> OAuthTokens {
        guard !refreshToken.isEmpty else { throw MicrosoftOAuthError.noRefreshToken }
        let response = try await requestTokens([
            "client_id": clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "scope": scopes.joined(separator: " "),
        ])
        return try makeTokens(from: response, previousRefreshToken: refreshToken)
    }

    /// IMAP and SMTP servers for a Microsoft address. Personal accounts (outlook.com,
    /// hotmail, live, msn) submit via smtp-mail.outlook.com, work and school accounts via
    /// smtp.office365.com. IMAP is the same for both.
    public static func defaultEndpoints(forEmail email: String) -> (imap: ServerEndpoint, smtp: ServerEndpoint) {
        let imap = ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls)
        let smtpHost = isPersonalAccount(email: email) ? "smtp-mail.outlook.com" : "smtp.office365.com"
        return (imap, ServerEndpoint(host: smtpHost, port: 587, security: .startTLS))
    }

    static func isPersonalAccount(email: String) -> Bool {
        guard let at = email.lastIndex(of: "@") else { return false }
        let labels = email[email.index(after: at)...].lowercased().split(separator: ".").map(String.init)
        guard let first = labels.first, ["outlook", "hotmail", "live", "msn", "windowslive"].contains(first) else {
            return false
        }
        // outlook.com, hotmail.de, but also hotmail.co.uk / live.com.au; not live.example.org.
        switch labels.count {
        case 2: return true
        case 3: return ["co", "com"].contains(labels[1])
        default: return false
        }
    }

    // MARK: - Internals

    /// Everything the authorize request asks consent for: `scopes`, then the additional
    /// scopes not already listed.
    var consentScopes: [String] {
        var seen = Set(scopes.map { $0.lowercased() })
        return scopes + additionalConsentScopes.filter { seen.insert($0.lowercased()).inserted }
    }

    func authorizeURL(redirectURI: String, state: String, codeChallenge: String) -> URL {
        var components = URLComponents(url: authority.appending(path: "authorize"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "scope", value: consentScopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "prompt", value: "select_account"),
        ]
        // URLComponents leaves "+" alone in queries; encode it so it is not read as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    func requestTokens(_ form: KeyValuePairs<String, String>) async throws -> TokenResponse {
        var request = URLRequest(url: authority.appending(path: "token"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = OAuthSupport.formEncode(form)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw MicrosoftOAuthError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data)
        guard (200..<300).contains(status) else {
            // React to `error` and `error_codes`, never to the description text (Microsoft:
            // "Never use this field to react to an error in your code").
            let codes = Set(decoded?.errorCodes ?? [])
            if decoded?.error == "consent_required" || !codes.isDisjoint(with: [65001, 65004]) {
                throw MicrosoftOAuthError.consentRequired(description: decoded?.errorDescription)
            }
            throw MicrosoftOAuthError.tokenEndpoint(status: status, error: decoded?.error, description: decoded?.errorDescription)
        }
        guard let decoded else { throw MicrosoftOAuthError.invalidTokenResponse }
        return decoded
    }

    func makeTokens(from response: TokenResponse, previousRefreshToken: String?) throws -> OAuthTokens {
        guard let accessToken = response.accessToken, !accessToken.isEmpty else {
            throw MicrosoftOAuthError.invalidTokenResponse
        }
        let refreshToken = response.refreshToken.flatMap { $0.isEmpty ? nil : $0 } ?? previousRefreshToken
        let lifetime = TimeInterval(response.expiresIn ?? 3600)
        return OAuthTokens(accessToken: accessToken, refreshToken: refreshToken, expiresAt: now().addingTimeInterval(lifetime))
    }
}
