import Foundation
import MacalCore
import Synchronization
import Testing
@testable import MacalAuth

/// Answers token requests and Graph requests separately and records every request.
final class RoutingTransport: HTTPTransport {
    struct Reply: Sendable {
        var status: Int
        var body: String
        var headers: [String: String] = [:]
    }

    private let state = Mutex<[URLRequest]>([])
    let token: Reply
    let graph: Reply

    init(token: Reply = Reply(status: 200, body: #"{"access_token":"graph-access","expires_in":3600}"#),
         graph: Reply = Reply(status: 202, body: "")) {
        self.token = token
        self.graph = graph
    }

    var requests: [URLRequest] { state.withLock { $0 } }
    var tokenRequests: [URLRequest] { requests.filter { $0.url?.host == "login.microsoftonline.com" } }
    var graphRequests: [URLRequest] { requests.filter { $0.url?.host == "graph.microsoft.com" } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        state.withLock { $0.append(request) }
        let reply = request.url?.host == "graph.microsoft.com" ? graph : token
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        return (Data(reply.body.utf8), response)
    }
}

private func formFields(_ request: URLRequest) -> [String: String] {
    var components = URLComponents()
    components.percentEncodedQuery = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}

private func makeAccount() -> MailAccount {
    MailAccount(
        displayName: "Test", emailAddress: "me@outlook.com", username: "me@outlook.com", auth: .microsoftOAuth,
        imap: ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls),
        smtp: ServerEndpoint(host: "smtp-mail.outlook.com", port: 587, security: .startTLS)
    )
}

private let outlookTokens = OAuthTokens(accessToken: "outlook-access", refreshToken: "r1", expiresAt: Date(timeIntervalSince1970: 1_900_000_000))

private let rawMessage = Data([
    "Date: Wed, 09 Dec 2026 12:00:00 +0100",
    "From: Me <me@outlook.com>",
    "To: \"Doe, Jane\" <jane@example.com>, bob@example.org",
    "Cc: =?utf-8?q?J=C3=B6rg?= <joerg@example.de>",
    "Subject: Hi",
    "MIME-Version: 1.0",
    "Content-Type: text/plain; charset=utf-8",
    "",
    "To: not-a-header@example.com",
    "",
].joined(separator: "\r\n").utf8)

@Suite struct GraphTokenTests {
    @Test func redeemsTheRefreshTokenForTheGraphResource() async throws {
        let transport = FakeTransport(body: #"{"access_token":"g","refresh_token":"r2","expires_in":3600}"#)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oauth = MicrosoftOAuth(transport: transport, openURL: { _ in false }, now: { now })
        let tokens = try await oauth.accessToken(forScopes: MicrosoftGraphMailSender.sendScopes, refreshToken: "r1")

        #expect(tokens == OAuthTokens(accessToken: "g", refreshToken: "r2", expiresAt: now.addingTimeInterval(3600)))
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://login.microsoftonline.com/common/oauth2/v2.0/token")
        #expect(request.httpMethod == "POST")
        let fields = formFields(request)
        #expect(fields["grant_type"] == "refresh_token")
        #expect(fields["refresh_token"] == "r1")
        #expect(fields["client_id"] == MicrosoftOAuth.defaultClientID)
        #expect(fields["scope"] == "https://graph.microsoft.com/Mail.Send offline_access")
    }

    @Test func keepsTheRefreshTokenWhenNoneIsReturned() async throws {
        let transport = FakeTransport(body: #"{"access_token":"g","expires_in":3600}"#)
        let tokens = try await MicrosoftOAuth(transport: transport, openURL: { _ in false })
            .accessToken(forScopes: ["https://graph.microsoft.com/Mail.Send"], refreshToken: "r1")
        #expect(tokens.refreshToken == "r1")
    }

    @Test func missingConsentIsReported() async throws {
        let bodies = [
            #"{"error":"invalid_grant","error_description":"AADSTS65001: no consent","error_codes":[65001]}"#,
            #"{"error":"consent_required","error_description":"needs consent"}"#,
        ]
        for body in bodies {
            let transport = FakeTransport(status: 400, body: body)
            await #expect(throws: MicrosoftOAuthError.self) {
                do {
                    _ = try await MicrosoftOAuth(transport: transport, openURL: { _ in false })
                        .accessToken(forScopes: ["https://graph.microsoft.com/Mail.Send"], refreshToken: "r1")
                } catch let error as MicrosoftOAuthError {
                    guard case .consentRequired = error else { Issue.record("unexpected \(error)"); throw error }
                    #expect(error.requiresSignIn)
                    throw error
                }
            }
        }
    }
}

@Suite struct GraphMailSenderTests {
    private func sender(_ transport: RoutingTransport, store: any CredentialStore = MemoryCredentialStore()) -> MicrosoftGraphMailSender {
        MicrosoftGraphMailSender(store: store, transport: transport)
    }

    private func expectGraphError(_ body: () async throws -> Void, _ check: (MicrosoftGraphError) -> Void) async {
        do {
            try await body()
            Issue.record("expected a failure")
        } catch let error as MicrosoftGraphError {
            check(error)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func sendPostsTheBase64MIMEToSendMail() async throws {
        let transport = RoutingTransport()
        let account = makeAccount()
        try await sender(transport).send(
            rawMessage: rawMessage, from: "me@outlook.com",
            recipients: ["jane@example.com", "bob@example.org", "joerg@example.de"],
            account: account, credential: .oauth(outlookTokens)
        )

        #expect(formFields(try #require(transport.tokenRequests.first))["scope"] == "https://graph.microsoft.com/Mail.Send offline_access")
        let request = try #require(transport.graphRequests.first)
        #expect(transport.graphRequests.count == 1)
        #expect(request.url?.absoluteString == "https://graph.microsoft.com/v1.0/me/sendMail")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer graph-access")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "text/plain")
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(Data(base64Encoded: body) == rawMessage, "no Bcc needed, so the message goes unchanged")
    }

    @Test func bccRecipientsAreAddedAsABccHeader() async throws {
        let transport = RoutingTransport()
        try await sender(transport).send(
            rawMessage: rawMessage, from: "me@outlook.com",
            recipients: ["JANE@example.com", "bob@example.org", "joerg@example.de", "hidden@example.net", "second@example.net", "hidden@example.net"],
            account: makeAccount(), credential: .oauth(outlookTokens)
        )
        let body = String(decoding: try #require(transport.graphRequests.first?.httpBody), as: UTF8.self)
        let sent = try #require(Data(base64Encoded: body))
        let expected = Data("Bcc: hidden@example.net,\r\n second@example.net\r\n".utf8) + rawMessage
        #expect(sent == expected)
        #expect(MicrosoftGraphMailSender.headerAddresses(in: sent, fields: ["bcc"]) == ["hidden@example.net", "second@example.net"])
    }

    @Test func addressListParsing() {
        let parse = MicrosoftGraphMailSender.addresses(inAddressList:)
        #expect(parse(#" "Doe, Jane <x@y.z>" <jane@example.com>, bob@example.org (Bob, x@y) "#) == ["jane@example.com", "bob@example.org"])
        #expect(parse("Team: a@example.com, B <b@example.com>;, c@example.com") == ["a@example.com", "b@example.com", "c@example.com"])
        #expect(parse("undisclosed-recipients:;") == [])
        // Only header lines count, folded lines included; the body is ignored.
        let raw = Data("To: a@example.com,\r\n\tb@example.com\r\nX-To: z@example.com\r\n\r\nCc: c@example.com\r\n".utf8)
        #expect(MicrosoftGraphMailSender.headerAddresses(in: raw, fields: ["to", "cc"]) == ["a@example.com", "b@example.com"])
    }

    @Test func headerInjectionInARecipientIsRefused() async {
        let transport = RoutingTransport()
        for bad in ["evil@example.com\r\nSubject: x", "a@b, c@d", "no-at-sign", "<a@b>"] {
            await expectGraphError({
                try await sender(transport).send(rawMessage: rawMessage, from: "me@outlook.com", recipients: [bad],
                                                 account: makeAccount(), credential: .oauth(outlookTokens))
            }) { #expect($0 == .invalidRecipient(bad)) }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func rotatedRefreshTokenIsPersistedInTheKeychain() async throws {
        let store = KeychainCredentialStore(service: "de.timanthonyalexander.Macal.tests.\(UUID().uuidString)")
        let account = makeAccount()
        defer { try? store.delete(for: account.id) }
        try store.save(.oauth(outlookTokens), for: account.id)

        let transport = RoutingTransport(token: .init(status: 200, body: #"{"access_token":"g","refresh_token":"r2","expires_in":3600}"#))
        try await sender(transport, store: store).verify(account: account, credential: .oauth(outlookTokens))

        // The Outlook access token stays; only the refresh token is replaced.
        var expected = outlookTokens
        expected.refreshToken = "r2"
        #expect(try store.credential(for: account.id) == .oauth(expected))
        #expect(transport.graphRequests.isEmpty, "verify must not call Graph")
    }

    @Test func unchangedRefreshTokenIsNotSaved() async throws {
        let store = MemoryCredentialStore()
        let account = makeAccount()
        try store.save(.oauth(outlookTokens), for: account.id)
        try await sender(RoutingTransport(), store: store).verify(account: account, credential: .oauth(outlookTokens))
        #expect(store.saveCount == 1)
    }

    @Test func removedAccountIsNotRecreated() async throws {
        let store = MemoryCredentialStore()
        let transport = RoutingTransport(token: .init(status: 200, body: #"{"access_token":"g","refresh_token":"r2"}"#))
        let account = makeAccount()
        try await sender(transport, store: store).verify(account: account, credential: .oauth(outlookTokens))
        #expect(try store.credential(for: account.id) == nil)
    }

    @Test func verifyWithoutConsentAsksForSignIn() async {
        let transport = RoutingTransport(token: .init(status: 400, body: #"{"error":"invalid_grant","error_codes":[65001]}"#))
        await expectGraphError({
            try await sender(transport).verify(account: makeAccount(), credential: .oauth(outlookTokens))
        }) { error in
            #expect(error == .sendPermissionMissing)
            #expect(error.requiresSignIn)
            #expect(error.localizedDescription.contains("sending permission"))
        }
    }

    @Test func refusedRefreshTokenAsksForSignIn() async {
        let transport = RoutingTransport(token: .init(status: 400, body: #"{"error":"invalid_grant","error_codes":[70000]}"#))
        await expectGraphError({
            try await sender(transport).send(rawMessage: rawMessage, from: "me@outlook.com", recipients: ["jane@example.com"],
                                             account: makeAccount(), credential: .oauth(outlookTokens))
        }) { error in
            guard case .signInRequired = error else { Issue.record("unexpected \(error)"); return }
            #expect(error.requiresSignIn)
        }
        #expect(transport.graphRequests.isEmpty)
    }

    @Test func tokenServerErrorIsTransient() async {
        let transport = RoutingTransport(token: .init(status: 503, body: #"{"error":"temporarily_unavailable"}"#))
        await expectGraphError({
            try await sender(transport).verify(account: makeAccount(), credential: .oauth(outlookTokens))
        }) { error in
            guard case .tokenRequestFailed = error else { Issue.record("unexpected \(error)"); return }
            #expect(!error.requiresSignIn)
        }
    }

    @Test func passwordCredentialIsRefused() async {
        let transport = RoutingTransport()
        await expectGraphError({
            try await sender(transport).verify(account: makeAccount(), credential: .password("pw"))
        }) { #expect($0 == .notSignedInWithMicrosoft) }
        await expectGraphError({
            try await sender(transport).verify(account: makeAccount(),
                                               credential: .oauth(OAuthTokens(accessToken: "a", refreshToken: nil, expiresAt: .now)))
        }) { #expect($0 == .notSignedInWithMicrosoft) }
        #expect(transport.requests.isEmpty)
    }

    private func sendError(status: Int, body: String, headers: [String: String] = [:]) async -> MicrosoftGraphError? {
        let transport = RoutingTransport(graph: .init(status: status, body: body, headers: headers))
        do {
            try await sender(transport).send(rawMessage: rawMessage, from: "me@outlook.com", recipients: ["jane@example.com"],
                                             account: makeAccount(), credential: .oauth(outlookTokens))
        } catch let error as MicrosoftGraphError {
            return error
        } catch {
            Issue.record("unexpected \(error)")
        }
        return nil
    }

    @Test func graphErrorsAreMapped() async throws {
        let unauthorized = try #require(await sendError(status: 401, body: #"{"error":{"code":"InvalidAuthenticationToken","message":"Access token is empty."}}"#))
        #expect(unauthorized == .http(status: 401, code: "InvalidAuthenticationToken", message: "Access token is empty.", retryAfter: nil))
        #expect(unauthorized.requiresSignIn)

        let forbidden = try #require(await sendError(status: 403, body: #"{"error":{"code":"ErrorAccessDenied","message":"Access is denied."}}"#))
        #expect(forbidden == .http(status: 403, code: "ErrorAccessDenied", message: "Access is denied.", retryAfter: nil))
        #expect(!forbidden.requiresSignIn)

        let throttled = try #require(await sendError(status: 429, body: #"{"error":{"code":"TooManyRequests","message":"Please retry again later."}}"#,
                                                     headers: ["Retry-After": "10"]))
        #expect(throttled == .http(status: 429, code: "TooManyRequests", message: "Please retry again later.", retryAfter: 10))
        #expect(!throttled.requiresSignIn)

        let badMIME = try #require(await sendError(status: 400, body: #"{"error":{"code":"ErrorMimeContentInvalidBase64String","message":"Invalid base64 string for MIME content."}}"#))
        #expect(badMIME == .http(status: 400, code: "ErrorMimeContentInvalidBase64String", message: "Invalid base64 string for MIME content.", retryAfter: nil))

        let unreadable = try #require(await sendError(status: 500, body: "<html>"))
        #expect(unreadable == .http(status: 500, code: nil, message: nil, retryAfter: nil))
    }

    @Test func retryAfterAsHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)  // Fri, 15 Jan 2027 08:00:00 GMT
        #expect(MicrosoftGraphMailSender.parseRetryAfter("Fri, 15 Jan 2027 08:00:30 GMT", now: now) == 30)
        #expect(MicrosoftGraphMailSender.parseRetryAfter(" 120 ", now: now) == 120)
        #expect(MicrosoftGraphMailSender.parseRetryAfter("soon", now: now) == nil)
    }
}
