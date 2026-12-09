import Foundation
import MacalKit

/// Checks an account against its servers before it is saved: IMAP login + logout, then an
/// SMTP connect + authenticate + quit. Errors carry the server's own text.
///
/// For Microsoft accounts an SMTP failure doesn't block: Microsoft rejects SMTP for some
/// personal accounts, and sending will move to Microsoft Graph. The failure comes back as a
/// warning instead. IMAP failures always throw.
nonisolated enum AccountVerifier {
    struct Failure: LocalizedError {
        let server: String
        let message: String

        var errorDescription: String? { "\(server): \(message)" }
    }

    /// Returns a warning to show when the account may be saved but sending isn't verified.
    @discardableResult
    static func verify(_ account: MailAccount, credential: Credential) async throws -> String? {
        do {
            let session = try await NIOIMAPSessionFactory().connect(account: account, credential: credential)
            await session.logout()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure(server: "Incoming mail server (IMAP)", message: error.localizedDescription)
        }
        do {
            try await SMTPClient().verify(account: account, credential: credential)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if account.auth == .microsoftOAuth {
                // Macal sends through Microsoft Graph when SMTP refuses, so check that path.
                do {
                    try await MicrosoftGraphMailSender(store: KeychainCredentialStore())
                        .verify(account: account, credential: credential)
                    return nil
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return "Sending isn’t verified yet: \(error.localizedDescription)"
                }
            }
            throw Failure(server: "Outgoing mail server (SMTP)", message: error.localizedDescription)
        }
        return nil
    }
}

/// Well-known server settings.
enum MailServers {
    static let gmailIMAP = ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls)
    static let gmailSMTP = ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls)
    static let appPasswordsURL = URL(string: "https://myaccount.google.com/apppasswords")!

    static func defaultPort(imap: Bool, security: ConnectionSecurity) -> Int {
        switch (imap, security) {
        case (true, .tls): 993
        case (true, .startTLS): 143
        case (false, .tls): 465
        case (false, .startTLS): 587
        }
    }

    /// "mail.example.com" for "tim@example.com", used only as a placeholder hint.
    static func hostHint(forEmail email: String) -> String {
        guard let at = email.lastIndex(of: "@") else { return "mail.example.com" }
        let domain = email[email.index(after: at)...].trimmingCharacters(in: .whitespaces)
        return domain.contains(".") ? "mail.\(domain)" : "mail.example.com"
    }

    static func isPlausibleEmail(_ email: String) -> Bool {
        let parts = email.trimmingCharacters(in: .whitespaces).split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
    }
}
