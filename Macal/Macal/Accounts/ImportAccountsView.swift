import AppKit
import MacalKit
import SwiftUI

/// Imports account settings from macOS Internet Accounts. Needs Full Disk Access, which is
/// only requested here, when the user asks for it.
struct ImportAccountsView: View {
    let onBack: () -> Void
    let onDone: () -> Void

    @Environment(AppModel.self) private var model
    @State private var phase: Phase = .loading
    @State private var items: [Item] = []
    @State private var task: Task<Void, Never>?
    @State private var signingInID: String?

    private enum Phase {
        case loading
        case needsFullDiskAccess
        case failed(String)
        case ready
    }

    struct Item: Identifiable {
        var candidate: ImportCandidate
        var isSelected = false
        var password = ""
        /// Entered by the user when Internet Accounts has no outgoing server for this account.
        var smtpHost = ""
        var signIn: MicrosoftSignInResult?
        var error: String?
        /// Added, but sending isn't verified (Microsoft refused SMTP).
        var warning: String?
        var isAdded = false

        var id: String { candidate.id }
        var isGoogle: Bool { candidate.imap.host == MailServers.gmailIMAP.host }

        var isReady: Bool {
            switch candidate.auth {
            case .password:
                !password.isEmpty && (candidate.smtp != nil || !smtpHost.trimmingCharacters(in: .whitespaces).isEmpty)
            case .microsoftOAuth:
                signIn != nil
            }
        }
    }

    var body: some View {
        AccountSheetPage(title: "Import from This Mac", subtitle: subtitle, isWorking: task != nil) {
            content
        } leading: {
            Button("Back") {
                task?.cancel()
                onBack()
            }
        } trailing: {
            trailingButton
        }
        .task { load() }
    }

    private var subtitle: String? {
        switch phase {
        case .ready where !items.isEmpty:
            "Macal can’t read passwords from Internet Accounts, so enter each one once."
        default:
            nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 120)
        case .needsFullDiskAccess:
            VStack(alignment: .leading, spacing: 12) {
                Text("To read your Internet Accounts, Macal needs Full Disk Access in System Settings > Privacy & Security.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(InternetAccountsImportError.fullDiskAccessSettingsURL)
                    }
                    Button("Try Again") { load() }
                }
            }
            .padding(20)
        case .failed(let message):
            Text(message)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(20)
        case .ready:
            if items.isEmpty {
                Text("There are no mail accounts in Internet Accounts.")
                    .foregroundStyle(.secondary)
                    .padding(20)
            } else {
                Form {
                    ForEach($items) { $item in
                        Section {
                            ImportItemRows(
                                item: $item,
                                isBusy: task != nil,
                                isSigningIn: signingInID == item.id,
                                signIn: { signIn(item.id) }
                            )
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(minHeight: 180, idealHeight: 420, maxHeight: 420)
            }
        }
    }

    @ViewBuilder
    private var trailingButton: some View {
        if case .ready = phase, !items.isEmpty {
            // Accounts still missing a password or sign-in stay selected for a later round.
            let ready = items.filter { $0.isSelected && !$0.isAdded && $0.isReady }
            if ready.isEmpty && items.contains(where: { $0.warning != nil }) {
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .disabled(task != nil)
            } else {
                Button(ready.count > 1 ? "Add \(ready.count) Accounts" : "Add Account", action: importSelected)
                    .keyboardShortcut(.defaultAction)
                    .disabled(ready.isEmpty || task != nil)
            }
        } else {
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func load() {
        phase = .loading
        let existing = model.accounts
        Task {
            let result = await Task.detached { () -> Result<[ImportCandidate], any Error> in
                Result { try InternetAccountsImporter().candidates(existing: existing) }
            }.value
            switch result {
            case .success(let candidates):
                items = candidates.map { Item(candidate: $0) }
                phase = .ready
            case .failure(let error as InternetAccountsImportError) where error == .fullDiskAccessRequired:
                phase = .needsFullDiskAccess
            case .failure(let error as InternetAccountsImportError):
                switch error {
                case .unreadableDatabase(let reason):
                    phase = .failed("Internet Accounts could not be read: \(reason)")
                case .databaseNotFound, .fullDiskAccessRequired:
                    items = []
                    phase = .ready
                }
            case .failure(let error):
                phase = .failed("Internet Accounts could not be read: \(error.localizedDescription)")
            }
        }
    }

    private func signIn(_ id: String) {
        guard task == nil else { return }
        signingInID = id
        task = Task {
            defer {
                task = nil
                signingInID = nil
            }
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].error = nil
            do {
                let result = try await MicrosoftOAuth().signIn()
                items[index].signIn = result
                items[index].isSelected = true
            } catch is CancellationError {
            } catch {
                items[index].error = error.localizedDescription
            }
        }
    }

    /// Verifies and adds each selected account in turn; failures stay selected with their error.
    private func importSelected() {
        task = Task {
            defer { task = nil }
            for index in items.indices where items[index].isSelected && !items[index].isAdded && items[index].isReady {
                items[index].error = nil
                guard let (account, credential) = Self.account(for: items[index]) else { continue }
                do {
                    items[index].warning = try await model.verifyAndAdd(account, credential: credential)
                    items[index].isAdded = true
                    items[index].password = ""
                } catch is CancellationError {
                    return
                } catch {
                    items[index].error = error.localizedDescription
                }
            }
            // Stay open while a warning is showing; Done closes the sheet then.
            if items.allSatisfy({ !$0.isSelected || $0.isAdded }) && items.allSatisfy({ $0.warning == nil }) {
                onDone()
            }
        }
    }

    private static func account(for item: Item) -> (MailAccount, Credential)? {
        let candidate = item.candidate
        switch candidate.auth {
        case .password:
            let smtp = candidate.smtp
                ?? ServerEndpoint(host: item.smtpHost.trimmingCharacters(in: .whitespaces), port: 465, security: .tls)
            let password = item.isGoogle ? item.password.filter { !$0.isWhitespace } : item.password
            let account = MailAccount(
                displayName: candidate.displayName, emailAddress: candidate.emailAddress,
                username: candidate.username, auth: .password, imap: candidate.imap, smtp: smtp,
                internetAccountsIdentifier: candidate.internetAccountsIdentifier)
            return (account, .password(password))
        case .microsoftOAuth:
            guard let signIn = item.signIn else { return nil }
            let endpoints = MicrosoftOAuth.defaultEndpoints(forEmail: signIn.email)
            let account = MailAccount(
                displayName: candidate.displayName, emailAddress: signIn.email, username: signIn.email,
                auth: .microsoftOAuth, imap: endpoints.imap, smtp: endpoints.smtp,
                internetAccountsIdentifier: candidate.internetAccountsIdentifier)
            return (account, .oauth(signIn.tokens))
        }
    }
}

private struct ImportItemRows: View {
    @Binding var item: ImportAccountsView.Item
    let isBusy: Bool
    let isSigningIn: Bool
    let signIn: () -> Void

    private var candidate: ImportCandidate { item.candidate }
    private var isDisabled: Bool { candidate.alreadyImported || item.isAdded }

    var body: some View {
        Toggle(isOn: $item.isSelected) {
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.displayName)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(isDisabled || isBusy)

        if item.isSelected && !isDisabled {
            switch candidate.auth {
            case .password:
                SecureField(item.isGoogle ? "App Password" : "Password", text: $item.password)
                    .disabled(isBusy)
                if item.isGoogle {
                    GmailAppPasswordNote()
                }
                if candidate.smtp == nil {
                    TextField(
                        "Outgoing Server", text: $item.smtpHost,
                        prompt: Text(MailServers.hostHint(forEmail: candidate.emailAddress)))
                        .autocorrectionDisabled()
                        .disabled(isBusy)
                }
            case .microsoftOAuth:
                LabeledContent {
                    if isSigningIn {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(item.signIn == nil ? "Sign In with Microsoft" : "Sign In Again", action: signIn)
                            .disabled(isBusy)
                    }
                } label: {
                    Text(item.signIn.map { "Signed in as \($0.email)" } ?? "Microsoft sign-in")
                        .foregroundStyle(.secondary)
                }
            }
        }
        if let error = item.error {
            Text(error)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let warning = item.warning {
            AccountWarning(text: warning)
        }
    }

    private var detail: String {
        if candidate.alreadyImported || item.isAdded { return "\(candidate.emailAddress) · Already in Macal" }
        return candidate.emailAddress
    }
}
