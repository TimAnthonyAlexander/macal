import Foundation
import MacalCore

public enum MicrosoftGraphError: Error, Sendable, Hashable {
    /// The credential is a password or has no refresh token.
    case notSignedInWithMicrosoft
    /// The user never granted Mail.Send (e.g. signed in before Macal asked for it).
    case sendPermissionMissing
    /// The refresh token was refused (expired, revoked).
    case signInRequired(reason: String)
    /// The token request failed for a reason that may go away (network, server error).
    case tokenRequestFailed(reason: String)
    /// Graph answered with an error. `code` and `message` come from Graph's error body;
    /// `retryAfter` (seconds) from the Retry-After header, e.g. on 429.
    case http(status: Int, code: String?, message: String?, retryAfter: TimeInterval?)
    /// A recipient that cannot be written into a header.
    case invalidRecipient(String)
    case network(String)

    /// True when only a new interactive sign-in can fix this.
    public var requiresSignIn: Bool {
        switch self {
        case .notSignedInWithMicrosoft, .sendPermissionMissing, .signInRequired: true
        case .http(let status, _, _, _): status == 401
        case .tokenRequestFailed, .invalidRecipient, .network: false
        }
    }
}

extension MicrosoftGraphError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notSignedInWithMicrosoft:
            "This account is not signed in with Microsoft. Sign in again."
        case .sendPermissionMissing:
            "Macal does not have permission to send mail for this Microsoft account. Sign in again so Macal can ask for sending permission."
        case .signInRequired(let reason):
            "Sign in again: \(reason)"
        case .tokenRequestFailed(let reason):
            "Could not renew the Microsoft sign-in: \(reason)"
        case .http(let status, let code, let message, _):
            if status == 401 { "Microsoft refused the sign-in for sending (\(code ?? "401")). Sign in again." }
            else if status == 429 { "Microsoft is limiting requests. Try again later." }
            else { "Microsoft Graph error \(status)\(code.map { " \($0)" } ?? ""): \(message ?? "no details")" }
        case .invalidRecipient(let address):
            "Invalid recipient address: \(address)"
        case .network(let detail):
            "Network error: \(detail)"
        }
    }
}

/// Sends mail through Microsoft Graph `POST /me/sendMail` with the raw MIME message, for
/// Microsoft accounts whose SMTP AUTH is disabled.
///
/// The stored credential stays the Outlook (IMAP/SMTP) token. For each call its refresh token
/// is redeemed for a Graph `Mail.Send` token; a rotated refresh token is written back to the
/// store so the Outlook refresh keeps working. Graph saves the sent message to Sent Items
/// itself, so callers must not also APPEND it over IMAP.
public struct MicrosoftGraphMailSender: MailSender {
    public static let defaultGraphBaseURL = URL(string: "https://graph.microsoft.com/v1.0")!
    /// The Graph token's scopes. `offline_access` makes Microsoft return a refresh token.
    public static let sendScopes = [MicrosoftOAuth.graphMailSendScope, "offline_access"]

    private let store: any CredentialStore
    private let transport: any HTTPTransport
    private let oauth: MicrosoftOAuth
    private let graphBaseURL: URL

    public init(
        store: any CredentialStore,
        transport: any HTTPTransport = URLSession.shared,
        clientID: String = MicrosoftOAuth.defaultClientID,
        authority: URL = MicrosoftOAuth.defaultAuthority,
        graphBaseURL: URL = MicrosoftGraphMailSender.defaultGraphBaseURL
    ) {
        self.store = store
        self.transport = transport
        self.oauth = MicrosoftOAuth(clientID: clientID, authority: authority, transport: transport)
        self.graphBaseURL = graphBaseURL
    }

    /// Obtains a Graph Mail.Send token, which proves consent, and sends nothing.
    public func verify(account: MailAccount, credential: Credential) async throws {
        _ = try await graphToken(account: account, credential: credential)
    }

    /// Graph takes the recipients from the To, Cc and Bcc headers of the MIME message.
    /// `rawMessage` carries no Bcc header (MessageBuilder strips it), so every address in
    /// `recipients` that is not in To/Cc/Bcc is added as a Bcc header to the copy sent to
    /// Graph. Exchange delivers to Bcc recipients without passing that header on. `from` is
    /// not used: Graph sends as the signed-in user, and the From header decides send-as.
    public func send(rawMessage: Data, from: String, recipients: [String], account: MailAccount, credential: Credential) async throws {
        let mime = try Self.addingBcc(to: rawMessage, recipients: recipients)
        let token = try await graphToken(account: account, credential: credential)

        var request = URLRequest(url: graphBaseURL.appending(path: "me/sendMail"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(mime.base64EncodedString().utf8)

        let (data, response) = try await perform(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw Self.graphError(status: status, data: data, response: response as? HTTPURLResponse)
        }
    }

    // MARK: - Token

    private func graphToken(account: MailAccount, credential: Credential) async throws -> String {
        guard case .oauth(let tokens) = credential, let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            throw MicrosoftGraphError.notSignedInWithMicrosoft
        }
        let graph: OAuthTokens
        do {
            graph = try await oauth.accessToken(forScopes: Self.sendScopes, refreshToken: refreshToken)
        } catch is CancellationError {
            throw CancellationError()
        } catch MicrosoftOAuthError.consentRequired {
            throw MicrosoftGraphError.sendPermissionMissing
        } catch let error as MicrosoftOAuthError where error.requiresSignIn {
            throw MicrosoftGraphError.signInRequired(reason: error.localizedDescription)
        } catch {
            throw MicrosoftGraphError.tokenRequestFailed(reason: error.localizedDescription)
        }
        if let rotated = graph.refreshToken, rotated != refreshToken {
            try persist(refreshToken: rotated, for: account.id)
        }
        return graph.accessToken
    }

    /// Replaces the refresh token of the stored Outlook token, keeping its access token.
    /// Does nothing when the account has no stored OAuth credential (it was removed).
    /// A concurrent Outlook refresh may still save the previous refresh token; that is
    /// harmless because Microsoft does not revoke a refresh token when it is used.
    private func persist(refreshToken: String, for accountID: UUID) throws {
        guard case .oauth(var stored) = try store.credential(for: accountID) else { return }
        stored.refreshToken = refreshToken
        try store.save(.oauth(stored), for: accountID)
    }

    // MARK: - HTTP

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw MicrosoftGraphError.network(error.localizedDescription)
        }
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable {
            var code: String?
            var message: String?
        }
        var error: Detail?
    }

    static func graphError(status: Int, data: Data, response: HTTPURLResponse?) -> MicrosoftGraphError {
        let detail = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
        let retryAfter = response?.value(forHTTPHeaderField: "Retry-After").flatMap { parseRetryAfter($0) }
        return .http(status: status, code: detail?.code, message: detail?.message, retryAfter: retryAfter)
    }

    /// Retry-After as delay-seconds or HTTP-date (RFC 9110 10.2.3).
    static func parseRetryAfter(_ value: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(trimmed), seconds >= 0 { return TimeInterval(seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: trimmed) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    // MARK: - Bcc

    /// `rawMessage` with a `Bcc:` header listing every recipient not already in its To, Cc
    /// or Bcc headers, or `rawMessage` unchanged when there is none.
    static func addingBcc(to rawMessage: Data, recipients: [String]) throws -> Data {
        let listed = Set(headerAddresses(in: rawMessage, fields: ["to", "cc", "bcc"]).map { $0.lowercased() })
        var seen = listed
        var hidden: [String] = []
        for recipient in recipients {
            let address = recipient.trimmingCharacters(in: .whitespaces)
            guard seen.insert(address.lowercased()).inserted else { continue }
            guard isSafeAddrSpec(address) else { throw MicrosoftGraphError.invalidRecipient(recipient) }
            hidden.append(address)
        }
        guard !hidden.isEmpty else { return rawMessage }
        // Header order does not matter (RFC 5322 3.6); prepending avoids touching the rest.
        var header = "Bcc: " + hidden[0]
        for address in hidden.dropFirst() { header += ",\r\n " + address }
        return Data((header + "\r\n").utf8) + rawMessage
    }

    /// A bare addr-spec that cannot break out of a header: one "@", no whitespace,
    /// control characters or address-list punctuation.
    static func isSafeAddrSpec(_ address: String) -> Bool {
        guard let at = address.lastIndex(of: "@"), at != address.startIndex,
              address.index(after: at) != address.endIndex else { return false }
        return address.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.controlCharacters.contains(scalar)
                && !",;<>()[]\\\"".unicodeScalars.contains(scalar)
        }
    }

    /// The addr-specs in the given header fields (lowercased names) of a raw message.
    static func headerAddresses(in rawMessage: Data, fields: Set<String>) -> [String] {
        let bytes = [UInt8](rawMessage)
        var end = bytes.count
        for index in bytes.indices where bytes[index] == 0x0A {
            // Header block ends at the first empty line (CRLF CRLF or LF LF).
            let next = index + 1
            if next < bytes.count, bytes[next] == 0x0A { end = index; break }
            if next + 1 < bytes.count, bytes[next] == 0x0D, bytes[next + 1] == 0x0A { end = index; break }
        }
        let text = String(decoding: bytes[..<end], as: UTF8.self)

        var unfolded: [String] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
            if let first = line.first, first == " " || first == "\t", !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += line
            } else {
                unfolded.append(line)
            }
        }
        var result: [String] = []
        for field in unfolded {
            guard let colon = field.firstIndex(of: ":") else { continue }
            let name = field[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard fields.contains(name) else { continue }
            result += addresses(inAddressList: String(field[field.index(after: colon)...]))
        }
        return result
    }

    /// Addr-specs in an RFC 5322 address-list: the angle-addr of each mailbox, or the bare
    /// addr-spec. Quoted strings and comments are skipped; groups ("name: a, b;") are read.
    static func addresses(inAddressList value: String) -> [String] {
        var result: [String] = []
        var plain = ""          // text outside quotes, comments and angle brackets
        var angleText = ""
        var inAngle = false
        var angleAddress: String?
        var inQuote = false
        var commentDepth = 0
        var escaped = false

        func finishMailbox() {
            let bare = plain.split(whereSeparator: \.isWhitespace).last { $0.contains("@") }.map(String.init)
            if let address = angleAddress ?? bare, address.contains("@") { result.append(address) }
            plain = ""
            angleAddress = nil
        }

        for character in value {
            if escaped {
                escaped = false
            } else if inQuote {
                if character == "\\" { escaped = true } else if character == "\"" { inQuote = false }
            } else if commentDepth > 0 {
                if character == "\\" { escaped = true }
                else if character == "(" { commentDepth += 1 }
                else if character == ")" { commentDepth -= 1 }
            } else if inAngle {
                if character == ">" {
                    inAngle = false
                    angleAddress = angleText.trimmingCharacters(in: .whitespaces)
                } else {
                    angleText.append(character)
                }
            } else {
                switch character {
                case "\"": inQuote = true
                case "(": commentDepth = 1
                case "<": inAngle = true; angleText = ""
                case ",", ";": finishMailbox()
                case ":": plain = ""  // group display name
                default: plain.append(character)
                }
            }
        }
        finishMailbox()
        return result
    }
}
