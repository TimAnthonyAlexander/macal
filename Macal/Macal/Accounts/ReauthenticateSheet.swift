import MacalKit
import SwiftUI

/// Asks for a new password, or a new Microsoft sign-in, when the stored credential stopped working.
struct ReauthenticateSheet: View {
    let account: MailAccount

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    private var isGoogle: Bool { account.imap.host == MailServers.gmailIMAP.host }

    var body: some View {
        AccountSheetPage(
            title: account.auth == .microsoftOAuth ? "Sign In Again" : "Enter Password",
            subtitle: account.auth == .microsoftOAuth
                ? "The sign-in for \(account.emailAddress) expired. Macal opens Microsoft’s sign-in page in your browser."
                : "The server didn’t accept the stored password for \(account.emailAddress).",
            error: error,
            isWorking: task != nil
        ) {
            if account.auth == .password {
                Form {
                    Section {
                        SecureField(isGoogle ? "App Password" : "Password", text: $password)
                    } footer: {
                        if isGoogle { GmailAppPasswordNote() }
                    }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(task != nil)
            } else {
                Spacer(minLength: 16)
            }
        } leading: {
            Button("Cancel", role: .cancel) {
                task?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        } trailing: {
            if account.auth == .microsoftOAuth {
                Button("Sign In with Microsoft") { submit { try await .oauth(MicrosoftOAuth().signIn().tokens) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(task != nil)
            } else {
                Button("Save") { submit { [password, isGoogle] in .password(isGoogle ? password.filter { !$0.isWhitespace } : password) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || task != nil)
            }
        }
        .frame(width: 460)
    }

    private func submit(_ makeCredential: @escaping () async throws -> Credential) {
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let credential = try await makeCredential()
                try await AccountVerifier.verify(account, credential: credential)
                try await model.replaceCredential(credential, for: account)
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
