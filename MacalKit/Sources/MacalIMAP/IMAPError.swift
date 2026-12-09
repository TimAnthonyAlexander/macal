import Foundation

/// Errors thrown by `IMAPConnection`. Messages never contain credentials.
public enum IMAPError: Error, Sendable, Equatable, LocalizedError {
    /// TCP connect failed (DNS, refused, unreachable, connect timeout).
    case connectionFailed(String)
    /// TLS handshake or certificate validation failed.
    case tlsFailed(String)
    /// The server refused STARTTLS.
    case startTLSUnsupported(String)
    /// The server did not answer in time.
    case timeout(String)
    /// LOGIN or AUTHENTICATE was answered with NO or BAD. Carries the server's text.
    case authenticationFailed(String)
    /// A command was answered with NO or BAD.
    case commandFailed(command: String, message: String)
    /// The server closed the connection (BYE or EOF).
    case connectionClosed(String)
    /// The server sent something the client could not parse or did not expect.
    case protocolError(String)
    /// The session was logged out or failed earlier and can no longer be used.
    case sessionClosed

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let message): "Could not connect to the IMAP server: \(message)"
        case .tlsFailed(let message): "Secure connection to the IMAP server failed: \(message)"
        case .startTLSUnsupported(let message): "The IMAP server does not support STARTTLS: \(message)"
        case .timeout(let what): "The IMAP server did not respond in time (\(what))."
        case .authenticationFailed(let message): "IMAP sign-in failed: \(message)"
        case .commandFailed(let command, let message): "IMAP \(command) failed: \(message)"
        case .connectionClosed(let message): "The IMAP server closed the connection: \(message)"
        case .protocolError(let message): "Unexpected IMAP response: \(message)"
        case .sessionClosed: "The IMAP session is closed."
        }
    }
}
