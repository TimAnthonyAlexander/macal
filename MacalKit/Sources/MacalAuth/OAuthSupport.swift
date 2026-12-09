import CryptoKit
import Foundation
import Security

/// Sends an HTTP request. `URLSession` conforms; tests inject a fake.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPTransport {
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, delegate: nil)
    }
}

/// PKCE, form encoding and JWT helpers.
enum OAuthSupport {
    static func randomURLSafe(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ string: some StringProtocol) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }

    /// PKCE verifier: 32 random bytes, 43 base64url characters (RFC 7636 4.1).
    static func makeCodeVerifier() -> String {
        randomURLSafe(byteCount: 32)
    }

    /// S256 challenge: base64url(SHA256(ASCII(verifier))) (RFC 7636 4.2).
    static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// `application/x-www-form-urlencoded`, percent-encoding everything but unreserved characters.
    static func formEncode(_ fields: KeyValuePairs<String, String>) -> Data {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~")
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        let body = fields.map { "\(encode($0.key))=\(encode($0.value))" }.joined(separator: "&")
        return Data(body.utf8)
    }

    /// Decodes a JWT's payload without verifying its signature. Only used for the id_token
    /// received directly from the token endpoint over TLS, to read the user's address.
    static func jwtClaims(_ jwt: String) -> IDTokenClaims? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let payload = base64URLDecode(parts[1]) else { return nil }
        return try? JSONDecoder().decode(IDTokenClaims.self, from: payload)
    }
}

struct IDTokenClaims: Decodable, Sendable, Equatable {
    var preferredUsername: String?
    var email: String?
    var name: String?

    enum CodingKeys: String, CodingKey {
        case preferredUsername = "preferred_username"
        case email
        case name
    }
}

/// A token endpoint response (success or error), decoded leniently.
struct TokenResponse: Decodable, Sendable {
    var accessToken: String?
    var refreshToken: String?
    var expiresIn: Int?
    var idToken: String?
    var error: String?
    var errorDescription: String?
    /// STS error numbers, e.g. 65001 (DelegationDoesNotExist: no consent for the scope).
    var errorCodes: [Int]?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case idToken = "id_token"
        case error
        case errorDescription = "error_description"
        case errorCodes = "error_codes"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        idToken = try container.decodeIfPresent(String.self, forKey: .idToken)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        errorDescription = try container.decodeIfPresent(String.self, forKey: .errorDescription)
        errorCodes = try? container.decodeIfPresent([Int].self, forKey: .errorCodes)
        // Some endpoints send expires_in as a string.
        if let number = try? container.decodeIfPresent(Int.self, forKey: .expiresIn) {
            expiresIn = number
        } else if let text = try? container.decodeIfPresent(String.self, forKey: .expiresIn) {
            expiresIn = Int(text)
        }
    }
}
