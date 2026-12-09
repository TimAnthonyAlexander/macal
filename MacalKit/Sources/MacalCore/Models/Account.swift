import Foundation

/// How a server connection is secured.
public enum ConnectionSecurity: String, Codable, Sendable, Hashable {
    /// TLS from the first byte (IMAP 993, SMTP 465).
    case tls
    /// Plain connection upgraded with STARTTLS (SMTP 587, IMAP 143).
    case startTLS
}

public struct ServerEndpoint: Codable, Sendable, Hashable {
    public var host: String
    public var port: Int
    public var security: ConnectionSecurity

    public init(host: String, port: Int, security: ConnectionSecurity) {
        self.host = host
        self.port = port
        self.security = security
    }
}

/// How Macal authenticates against IMAP and SMTP for an account.
public enum AuthMethod: String, Codable, Sendable, Hashable {
    /// Plain password or Gmail app password (IMAP LOGIN / SMTP AUTH PLAIN).
    case password
    /// Microsoft identity platform OAuth (IMAP/SMTP XOAUTH2).
    case microsoftOAuth
}

/// A mail account owned by Macal. Secrets are never stored here; see `CredentialStore`.
public struct MailAccount: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    /// Shown in the sidebar, e.g. "Work".
    public var displayName: String
    /// The address mail is sent from.
    public var emailAddress: String
    /// The login name for IMAP/SMTP (often equal to `emailAddress`).
    public var username: String
    public var auth: AuthMethod
    public var imap: ServerEndpoint
    public var smtp: ServerEndpoint
    /// `ZACCOUNT.ZIDENTIFIER` of the Internet Accounts entry this was imported from, if any.
    public var internetAccountsIdentifier: String?
    /// The name recipients see, e.g. "Tim Anthony Alexander". Nil sends the bare address.
    public var senderName: String?
    /// Appended to new messages, replies and forwards, separated by "-- ". Nil or empty: none.
    public var signature: String?

    public init(
        id: UUID = UUID(),
        displayName: String,
        emailAddress: String,
        username: String,
        auth: AuthMethod,
        imap: ServerEndpoint,
        smtp: ServerEndpoint,
        internetAccountsIdentifier: String? = nil,
        senderName: String? = nil,
        signature: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.emailAddress = emailAddress
        self.username = username
        self.auth = auth
        self.imap = imap
        self.smtp = smtp
        self.internetAccountsIdentifier = internetAccountsIdentifier
        self.senderName = senderName
        self.signature = signature
    }

    /// The From address with the sender name, as written into outgoing headers.
    public var fromAddress: EmailAddress {
        let name = senderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return EmailAddress(name: name?.isEmpty == false ? name : nil, address: emailAddress)
    }
}

/// The secret part of an account, kept in the Keychain.
public enum Credential: Codable, Sendable, Hashable {
    case password(String)
    case oauth(OAuthTokens)
}

public struct OAuthTokens: Codable, Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date

    public init(accessToken: String, refreshToken: String?, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}
