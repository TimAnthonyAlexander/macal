import Foundation
import MacalCore
import Testing
@testable import MacalSMTP

/// Live checks against Gmail. Only connect, EHLO, STARTTLS, AUTH and QUIT: `verify` never
/// sends a message. Run with `MACAL_LIVE_TESTS=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
struct SMTPLiveTests {
    /// The Gmail test account, from `MACAL_LIVE_GMAIL_USER`.
    private static let username = ProcessInfo.processInfo.environment["MACAL_LIVE_GMAIL_USER"] ?? ""
    /// Its app password: `MACAL_LIVE_GMAIL_PASSWORD_FILE`, or the gitignored
    /// `credentials/live-gmail-app-password.txt` at the repository root.
    private static let passwordFile = ProcessInfo.processInfo.environment["MACAL_LIVE_GMAIL_PASSWORD_FILE"]
        ?? URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // MacalSMTPTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // MacalKit
            .deletingLastPathComponent()  // repository root
            .appendingPathComponent("credentials/live-gmail-app-password.txt").path

    private func appPassword() throws -> String {
        let raw = try String(contentsOfFile: Self.passwordFile, encoding: .utf8)
        return String(raw.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    private func gmail(port: Int, security: ConnectionSecurity) -> MailAccount {
        MailAccount(
            displayName: "Gmail", emailAddress: Self.username, username: Self.username, auth: .password,
            imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.gmail.com", port: port, security: security)
        )
    }

    @Test func gmailImplicitTLS() async throws {
        try await SMTPClient().verify(account: gmail(port: 465, security: .tls), credential: .password(appPassword()))
    }

    @Test func gmailStartTLS() async throws {
        try await SMTPClient().verify(account: gmail(port: 587, security: .startTLS), credential: .password(appPassword()))
    }
}
