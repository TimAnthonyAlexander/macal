import Foundation
import MacalCore
import Synchronization
import Testing
@testable import MacalAuth

@Suite struct PKCETests {
    @Test func rfc7636AppendixBVector() {
        #expect(OAuthSupport.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func verifierShape() {
        let verifier = OAuthSupport.makeCodeVerifier()
        #expect(verifier.count == 43)
        #expect(verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(verifier != OAuthSupport.makeCodeVerifier())
    }
}

@Suite struct EncodingTests {
    @Test func formEncoding() {
        let body = OAuthSupport.formEncode([
            "scope": "https://outlook.office.com/SMTP.Send offline_access",
            "redirect_uri": "http://localhost:51234",
            "code": "a+b/c=d&e",
            "safe": "AZaz09-._~",
        ])
        #expect(String(decoding: body, as: UTF8.self) == "scope=https%3A%2F%2Foutlook.office.com%2FSMTP.Send%20offline_access"
            + "&redirect_uri=http%3A%2F%2Flocalhost%3A51234&code=a%2Bb%2Fc%3Dd%26e&safe=AZaz09-._~")
    }

    @Test func jwtClaims() throws {
        func segment(_ json: String) -> String { OAuthSupport.base64URL(Data(json.utf8)) }
        // Payload chosen so its base64 needs padding and contains URL-safe characters.
        let payload = #"{"preferred_username":"joe@outlook.de","email":"t@example.com","name":"Tim ÄÖ ~~?"}"#
        let jwt = segment(#"{"alg":"none"}"#) + "." + segment(payload) + ".sig"
        let claims = try #require(OAuthSupport.jwtClaims(jwt))
        #expect(claims == IDTokenClaims(preferredUsername: "joe@outlook.de", email: "t@example.com", name: "Tim ÄÖ ~~?"))
        #expect(OAuthSupport.jwtClaims("not-a-jwt") == nil)
        #expect(OAuthSupport.jwtClaims("a.!!!.c") == nil)
    }

    @Test func authorizeURLCarriesPKCEAndState() throws {
        let oauth = MicrosoftOAuth()
        let url = oauth.authorizeURL(redirectURI: "http://localhost:4242", state: "st-ate", codeChallenge: "chal_lenge")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(components.host == "login.microsoftonline.com")
        #expect(components.path == "/common/oauth2/v2.0/authorize")
        #expect(items["client_id"] == "d2a63198-a54f-4e63-839d-24033a09ae52")
        #expect(items["redirect_uri"] == "http://localhost:4242")
        #expect(items["code_challenge"] == "chal_lenge")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["state"] == "st-ate")
        #expect(items["scope"] == "https://outlook.office.com/IMAP.AccessAsUser.All https://outlook.office.com/SMTP.Send offline_access openid profile email"
            + " https://graph.microsoft.com/Mail.Send")
    }

    @Test func defaultEndpoints() {
        for personal in ["a@outlook.com", "a@outlook.de", "a@hotmail.com", "a@Hotmail.co.uk", "a@live.com", "a@msn.com"] {
            #expect(MicrosoftOAuth.defaultEndpoints(forEmail: personal).smtp.host == "smtp-mail.outlook.com", "\(personal)")
        }
        for work in ["a@contoso.com", "a@live.example.org", "a@outlook.contoso.com", "nonsense"] {
            #expect(MicrosoftOAuth.defaultEndpoints(forEmail: work).smtp.host == "smtp.office365.com", "\(work)")
        }
        let endpoints = MicrosoftOAuth.defaultEndpoints(forEmail: "a@outlook.com")
        #expect(endpoints.imap == ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls))
        #expect(endpoints.smtp.port == 587)
        #expect(endpoints.smtp.security == .startTLS)
    }
}

/// Records requests and answers with a canned response.
final class FakeTransport: HTTPTransport {
    private let state = Mutex<[URLRequest]>([])
    let status: Int
    let body: String

    init(status: Int = 200, body: String) {
        self.status = status
        self.body = body
    }

    var requests: [URLRequest] { state.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        state.withLock { $0.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

@Suite struct RefreshTests {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func oauth(_ transport: FakeTransport) -> MicrosoftOAuth {
        let now = fixedNow
        return MicrosoftOAuth(transport: transport, openURL: { _ in false }, now: { now })
    }

    private func formFields(_ request: URLRequest) -> [String: String] {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        var components = URLComponents()
        components.percentEncodedQuery = body
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    @Test func refreshPostsTheGrantAndKeepsTheOldRefreshToken() async throws {
        let transport = FakeTransport(body: #"{"access_token":"new-access","expires_in":"3599","token_type":"Bearer"}"#)
        let old = OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: fixedNow)
        let refreshed = try await oauth(transport).refreshTokens(old)

        #expect(refreshed == OAuthTokens(accessToken: "new-access", refreshToken: "old-refresh", expiresAt: fixedNow.addingTimeInterval(3599)))
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://login.microsoftonline.com/common/oauth2/v2.0/token")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let fields = formFields(request)
        #expect(fields["grant_type"] == "refresh_token")
        #expect(fields["refresh_token"] == "old-refresh")
        #expect(fields["client_id"] == "d2a63198-a54f-4e63-839d-24033a09ae52")
        #expect(fields["scope"]?.contains("https://outlook.office.com/SMTP.Send") == true)
    }

    @Test func refreshUsesARotatedRefreshToken() async throws {
        let transport = FakeTransport(body: #"{"access_token":"a2","refresh_token":"r2","expires_in":3600}"#)
        let refreshed = try await oauth(transport).refreshTokens(OAuthTokens(accessToken: "a1", refreshToken: "r1", expiresAt: fixedNow))
        #expect(refreshed.refreshToken == "r2")
    }

    @Test func invalidGrantRequiresSignIn() async throws {
        let transport = FakeTransport(status: 400, body: #"{"error":"invalid_grant","error_description":"AADSTS70000: expired"}"#)
        do {
            _ = try await oauth(transport).refreshTokens(OAuthTokens(accessToken: "a", refreshToken: "r", expiresAt: fixedNow))
            Issue.record("expected a failure")
        } catch let error as MicrosoftOAuthError {
            #expect(error == .tokenEndpoint(status: 400, error: "invalid_grant", description: "AADSTS70000: expired"))
            #expect(error.requiresSignIn)
        }
    }

    @Test func missingRefreshToken() async {
        let transport = FakeTransport(body: "{}")
        await #expect(throws: MicrosoftOAuthError.noRefreshToken) {
            try await oauth(transport).refreshTokens(OAuthTokens(accessToken: "a", refreshToken: nil, expiresAt: fixedNow))
        }
        #expect(transport.requests.isEmpty)
    }
}

@Suite struct LoopbackListenerTests {
    private func get(_ url: String) async throws -> Int {
        let (_, response) = try await URLSession.shared.data(from: URL(string: url)!)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    @Test func deliversTheRedirectWithMatchingStateOnIPv4AndIPv6() async throws {
        for host in ["127.0.0.1", "[::1]"] {
            let listener = LoopbackRedirectListener(expectedState: "s1")
            let port = try await listener.start()
            defer { listener.stop() }

            #expect(try await get("http://\(host):\(port)/favicon.ico") == 404)
            #expect(try await get("http://\(host):\(port)/?code=evil&state=wrong") == 400)
            #expect(try await get("http://\(host):\(port)/?code=abc%2B1&state=s1") == 200)
            let query = try await listener.waitForRedirect()
            #expect(query["code"] == "abc+1")
            #expect(query["state"] == "s1")
        }
    }

    @Test func failEndsTheWait() async throws {
        let listener = LoopbackRedirectListener(expectedState: "s")
        _ = try await listener.start()
        defer { listener.stop() }
        listener.fail(MicrosoftOAuthError.timedOut)
        await #expect(throws: MicrosoftOAuthError.timedOut) { try await listener.waitForRedirect() }
    }

    @Test func cancellationEndsTheWait() async throws {
        let listener = LoopbackRedirectListener(expectedState: "s")
        _ = try await listener.start()
        defer { listener.stop() }
        let task = Task { try await listener.waitForRedirect() }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func signInTimesOut() async throws {
        let oauth = MicrosoftOAuth(timeout: .milliseconds(200), transport: FakeTransport(body: "{}"), openURL: { _ in true })
        await #expect(throws: MicrosoftOAuthError.timedOut) { try await oauth.signIn() }
    }

    @Test func signInExchangesTheCodeAndReadsTheEmail() async throws {
        let idPayload = OAuthSupport.base64URL(Data(#"{"preferred_username":"joe@outlook.de","name":"Tim"}"#.utf8))
        let transport = FakeTransport(body: #"{"access_token":"at","refresh_token":"rt","expires_in":3600,"id_token":"e30.\#(idPayload).x"}"#)
        // Stands in for the browser: follows the authorize URL's redirect with its state.
        let oauth = MicrosoftOAuth(transport: transport, openURL: { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let redirect = items.first { $0.name == "redirect_uri" }?.value ?? ""
            let state = items.first { $0.name == "state" }?.value ?? ""
            Task { _ = try? await URLSession.shared.data(from: URL(string: "\(redirect)/?code=the-code&state=\(state)")!) }
            return true
        })
        let result = try await oauth.signIn()
        #expect(result.email == "joe@outlook.de")
        #expect(result.displayName == "Tim")
        #expect(result.tokens.accessToken == "at")
        #expect(result.tokens.refreshToken == "rt")

        let request = try #require(transport.requests.first)
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("grant_type=authorization_code"))
        #expect(body.contains("code=the-code"))
        #expect(body.contains("code_verifier="))
        // A token request may name one resource only: the code is redeemed for Outlook.
        #expect(body.contains("SMTP.Send"))
        #expect(!body.contains("graph.microsoft.com"))
    }
}
