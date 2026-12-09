import Foundation

/// One recipient the server refused during RCPT TO.
public struct SMTPRecipientRejection: Sendable, Hashable {
    public var recipient: String
    public var code: Int
    public var message: String

    public init(recipient: String, code: Int, message: String) {
        self.recipient = recipient
        self.code = code
        self.message = message
    }
}

public enum SMTPError: Error, Sendable, Hashable {
    /// Could not connect, or the connection dropped.
    case connection(String)
    /// The connect or a server reply took longer than the configured timeout.
    case timeout
    /// TLS handshake or certificate validation failed.
    case tls(String)
    /// The endpoint is configured for STARTTLS but the server does not offer it.
    case startTLSUnavailable
    /// Refused to authenticate because the connection is not encrypted.
    case insecureConnection
    /// The server offers none of the SASL mechanisms this credential can use.
    case authenticationUnsupported(advertised: [String])
    /// The server refused the credentials. `message` is the server's text plus, for XOAUTH2,
    /// the decoded error challenge.
    case authenticationFailed(code: Int, message: String)
    /// A command got an unexpected reply.
    case rejected(command: String, code: Int, message: String)
    /// At least one recipient was refused. Nothing was sent.
    case recipientsRejected([SMTPRecipientRejection])
    /// The message is larger than the server's advertised SIZE limit.
    case messageTooLarge(size: Int, limit: Int)
    /// An address contains non-ASCII characters and the server does not offer SMTPUTF8.
    case smtputf8Unsupported
    /// An address is empty or contains characters that cannot appear in an SMTP path.
    case invalidAddress(String)
    case noRecipients
    /// The server sent something that is not valid SMTP.
    case protocolViolation(String)
}

extension SMTPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connection(let detail): "Connection failed: \(detail)"
        case .timeout: "The mail server did not respond in time."
        case .tls(let detail): "Secure connection failed: \(detail)"
        case .startTLSUnavailable: "The server does not offer STARTTLS, so a secure connection is not possible."
        case .insecureConnection: "Refusing to sign in over an unencrypted connection."
        case .authenticationUnsupported(let advertised):
            "The server offers no supported sign-in method (offered: \(advertised.isEmpty ? "none" : advertised.joined(separator: ", ")))."
        case .authenticationFailed(let code, let message): "Sign-in failed (\(code)): \(message)"
        case .rejected(let command, let code, let message): "\(command) rejected (\(code)): \(message)"
        case .recipientsRejected(let rejections):
            "Recipients rejected: " + rejections.map { "\($0.recipient) (\($0.code) \($0.message))" }.joined(separator: "; ")
        case .messageTooLarge(let size, let limit): "The message (\(size) bytes) exceeds the server limit of \(limit) bytes."
        case .smtputf8Unsupported: "The server does not accept internationalized addresses (SMTPUTF8)."
        case .invalidAddress(let address): "Invalid address: \(address)"
        case .noRecipients: "The message has no recipients."
        case .protocolViolation(let detail): "Unexpected server response: \(detail)"
        }
    }
}
