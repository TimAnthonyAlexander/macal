import MacalKit
import SwiftUI

/// Add an account: import from Internet Accounts, Microsoft, Gmail, or any IMAP server.
struct AddAccountSheet: View {
    enum Path {
        case importFromMac, microsoft, gmail, other
    }

    @Environment(\.dismiss) private var dismiss
    @State private var path: Path?

    var body: some View {
        Group {
            switch path {
            case nil: chooser
            case .importFromMac: ImportAccountsView(onBack: back, onDone: { dismiss() })
            case .microsoft: MicrosoftAccountForm(onBack: back, onDone: { dismiss() })
            case .gmail: GmailAccountForm(onBack: back, onDone: { dismiss() })
            case .other: OtherAccountForm(onBack: back, onDone: { dismiss() })
            }
        }
        .frame(width: 500)
    }

    private func back() { path = nil }

    private var chooser: some View {
        AccountSheetPage(title: "Add Account") {
            Form {
                Section {
                    choice("Import from This Mac", "Accounts from System Settings > Internet Accounts.", .importFromMac)
                    choice("Microsoft Account", "Outlook.com, Hotmail and Microsoft 365.", .microsoft)
                    choice("Gmail", "Google Mail with an app password.", .gmail)
                    choice("Other IMAP Account", "Any provider that offers IMAP and SMTP.", .other)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
        } leading: {
            EmptyView()
        } trailing: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func choice(_ title: String, _ detail: String, _ target: Path) -> some View {
        Button {
            path = target
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension AppModel {
    /// Verifies the account against its servers, then stores it. Throws the server's error.
    /// Returns the verifier's warning when the account was saved with sending unverified.
    @discardableResult
    func verifyAndAdd(_ account: MailAccount, credential: Credential) async throws -> String? {
        if accounts.contains(where: {
            $0.emailAddress.caseInsensitiveCompare(account.emailAddress) == .orderedSame
                && $0.imap.host.caseInsensitiveCompare(account.imap.host) == .orderedSame
        }) {
            throw DuplicateAccountError(email: account.emailAddress)
        }
        let warning = try await AccountVerifier.verify(account, credential: credential)
        try await add(account, credential: credential)
        return warning
    }
}

struct DuplicateAccountError: LocalizedError {
    let email: String
    var errorDescription: String? { "\(email) is already in Macal." }
}

// MARK: - Gmail

struct GmailAccountForm: View {
    let onBack: () -> Void
    let onDone: () -> Void

    @Environment(AppModel.self) private var model
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        AccountSheetPage(title: "Gmail", error: error, isWorking: task != nil) {
            Form {
                Section {
                    TextField("Email Address", text: $email, prompt: Text("name@gmail.com"))
                        .autocorrectionDisabled()
                    SecureField("App Password", text: $password)
                } footer: {
                    GmailAppPasswordNote()
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(task != nil)
        } leading: {
            Button("Back") {
                task?.cancel()
                onBack()
            }
        } trailing: {
            Button("Add Account", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid || task != nil)
        }
    }

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespaces) }
    /// Google shows app passwords in groups of four; the spaces are not part of it.
    private var appPassword: String { password.filter { !$0.isWhitespace } }
    private var isValid: Bool { MailServers.isPlausibleEmail(trimmedEmail) && !appPassword.isEmpty }

    private func submit() {
        error = nil
        let account = MailAccount(
            displayName: trimmedEmail, emailAddress: trimmedEmail, username: trimmedEmail, auth: .password,
            imap: MailServers.gmailIMAP, smtp: MailServers.gmailSMTP)
        let credential = Credential.password(appPassword)
        task = Task {
            defer { task = nil }
            do {
                try await model.verifyAndAdd(account, credential: credential)
                onDone()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Microsoft

struct MicrosoftAccountForm: View {
    let onBack: () -> Void
    let onDone: () -> Void

    @Environment(AppModel.self) private var model
    @State private var status: String?
    @State private var error: String?
    /// Set when the account was saved but SMTP didn't verify; the sheet stays open to show it.
    @State private var warning: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        AccountSheetPage(
            title: "Microsoft Account",
            subtitle: warning == nil
                ? "Macal opens Microsoft’s sign-in page in your browser."
                : "The account was added.",
            error: error,
            warning: warning,
            isWorking: task != nil
        ) {
            if let status {
                Text(status)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
            }
            Spacer(minLength: 16)
        } leading: {
            if warning == nil {
                Button("Back") {
                    task?.cancel()
                    onBack()
                }
            }
        } trailing: {
            if warning != nil {
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            } else if task != nil {
                Button("Cancel") { task?.cancel() }
            } else {
                Button("Sign In with Microsoft", action: signIn)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func signIn() {
        error = nil
        status = "Waiting for the sign-in in your browser…"
        task = Task {
            defer {
                task = nil
                status = nil
            }
            do {
                let result = try await MicrosoftOAuth().signIn()
                status = "Checking \(result.email)…"
                let endpoints = MicrosoftOAuth.defaultEndpoints(forEmail: result.email)
                let account = MailAccount(
                    displayName: result.email, emailAddress: result.email, username: result.email,
                    auth: .microsoftOAuth, imap: endpoints.imap, smtp: endpoints.smtp)
                if let warning = try await model.verifyAndAdd(account, credential: .oauth(result.tokens)) {
                    self.warning = warning
                } else {
                    onDone()
                }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Other IMAP

struct OtherAccountForm: View {
    let onBack: () -> Void
    let onDone: () -> Void

    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var email = ""
    @State private var username = ""
    @State private var password = ""
    @State private var imapHost = ""
    @State private var imapPort = 993
    @State private var imapSecurity = ConnectionSecurity.tls
    @State private var smtpHost = ""
    @State private var smtpPort = 465
    @State private var smtpSecurity = ConnectionSecurity.tls
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        AccountSheetPage(title: "Other IMAP Account", error: error, isWorking: task != nil) {
            Form {
                Section {
                    TextField("Email Address", text: $email, prompt: Text("name@example.com"))
                        .autocorrectionDisabled()
                    TextField("Username", text: $username, prompt: Text(trimmed(email).isEmpty ? "Usually your email address" : trimmed(email)))
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                    TextField("Description", text: $name, prompt: Text(trimmed(email).isEmpty ? "Shown in Mailboxes" : trimmed(email)))
                }
                Section("Incoming Mail (IMAP)") {
                    ServerFields(isIMAP: true, host: $imapHost, port: $imapPort, security: $imapSecurity, hostHint: hostHint)
                }
                Section("Outgoing Mail (SMTP)") {
                    ServerFields(isIMAP: false, host: $smtpHost, port: $smtpPort, security: $smtpSecurity, hostHint: hostHint)
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 200, idealHeight: 470, maxHeight: 470)
            .disabled(task != nil)
        } leading: {
            Button("Back") {
                task?.cancel()
                onBack()
            }
        } trailing: {
            Button("Add Account", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid || task != nil)
        }
    }

    private var hostHint: String { MailServers.hostHint(forEmail: trimmed(email)) }

    private var isValid: Bool {
        MailServers.isPlausibleEmail(trimmed(email)) && !password.isEmpty
            && !trimmed(imapHost).isEmpty && !trimmed(smtpHost).isEmpty
            && (1...65535).contains(imapPort) && (1...65535).contains(smtpPort)
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces) }

    private func submit() {
        error = nil
        let address = trimmed(email)
        let account = MailAccount(
            displayName: trimmed(name).isEmpty ? address : trimmed(name),
            emailAddress: address,
            username: trimmed(username).isEmpty ? address : trimmed(username),
            auth: .password,
            imap: ServerEndpoint(host: trimmed(imapHost), port: imapPort, security: imapSecurity),
            smtp: ServerEndpoint(host: trimmed(smtpHost), port: smtpPort, security: smtpSecurity))
        let credential = Credential.password(password)
        task = Task {
            defer { task = nil }
            do {
                try await model.verifyAndAdd(account, credential: credential)
                onDone()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
