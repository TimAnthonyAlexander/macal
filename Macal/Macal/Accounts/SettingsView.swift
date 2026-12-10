import MacalKit
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Accounts", systemImage: "at") {
                AccountsSettingsView()
            }
            Tab("Calendars", systemImage: "calendar") {
                CalendarsSettingsView()
            }
            Tab("Availability", systemImage: "clock") {
                AvailabilitySettingsView()
            }
        }
        .frame(width: 720, height: 500)
    }
}

/// Which calendars the calendar view shows.
struct CalendarsSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = model.calendarStore
        if store.access == .granted {
            CalendarListView(store: store)
        } else {
            CalendarAccessView(store: store)
        }
    }
}

/// Account list with add and remove on the left, the selected account's settings on the right.
struct AccountsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: UUID?
    @State private var isAdding = false
    @State private var isExporting = false
    @State private var importRequest: AccountFileRequest?
    @State private var pendingRemoval: MailAccount?
    @State private var removalError: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selectedID) {
                    ForEach(model.accounts) { account in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayName)
                                .lineLimit(1)
                            Text(account.emailAddress)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 3)
                        .tag(account.id)
                    }
                }
                .listStyle(.bordered)
                .alternatingRowBackgrounds(.disabled)
                .overlay {
                    if model.accounts.isEmpty {
                        Text("No Accounts")
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 0) {
                    Button {
                        isAdding = true
                    } label: {
                        Image(systemName: "plus").frame(width: 24, height: 20)
                    }
                    .accessibilityLabel("Add Account")
                    .help("Add Account")
                    Divider().frame(height: 14)
                    Button {
                        pendingRemoval = selectedAccount
                    } label: {
                        Image(systemName: "minus").frame(width: 24, height: 20)
                    }
                    .disabled(selectedAccount == nil)
                    .accessibilityLabel("Remove Account")
                    .help("Remove Account")
                    Divider().frame(height: 14)
                    Menu {
                        Button("Export Accounts…") { isExporting = true }
                            .disabled(model.accounts.isEmpty)
                        Button("Import Accounts…") { importRequest = AccountFileRequest.choose() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .frame(width: 28, height: 20)
                    .accessibilityLabel("Export or Import Accounts")
                    .help("Export or Import Accounts")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 4)
            }
            .frame(width: 220)
            .padding([.leading, .top, .bottom], 20)

            Group {
                if let account = selectedAccount {
                    AccountEditor(account: account)
                        .id(account.id)
                } else {
                    Text(model.accounts.isEmpty ? "Add a mail account with the + button." : "Select an account.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $isAdding) {
            AddAccountSheet()
        }
        .sheet(isPresented: $isExporting) {
            ExportAccountsSheet()
        }
        .sheet(item: $importRequest) { request in
            ImportAccountsFileSheet(request: request)
        }
        .confirmationDialog(
            "Remove “\(pendingRemoval?.displayName ?? "")”?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { account in
            Button("Remove Account", role: .destructive) { remove(account) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its mail is removed from this Mac and its password or sign-in is deleted from the Keychain. Nothing changes on the server.")
        }
        .alert("Couldn’t Remove Account", isPresented: Binding(
            get: { removalError != nil }, set: { if !$0 { removalError = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(removalError ?? "")
        }
        .onAppear {
            if selectedID == nil { selectedID = model.accounts.first?.id }
            consumeAddRequest()
        }
        .onChange(of: model.wantsAddAccount) { consumeAddRequest() }
        .onChange(of: model.accounts) { _, accounts in
            if let id = selectedID, accounts.contains(where: { $0.id == id }) { return }
            selectedID = accounts.last?.id
        }
    }

    private var selectedAccount: MailAccount? {
        selectedID.flatMap(model.account(withID:))
    }

    private func consumeAddRequest() {
        guard model.wantsAddAccount else { return }
        model.wantsAddAccount = false
        isAdding = true
    }

    private func remove(_ account: MailAccount) {
        Task {
            do {
                try await model.remove(account)
            } catch {
                removalError = error.localizedDescription
            }
        }
    }
}

/// Edits one account. Changing anything but the description is verified against the servers
/// with the stored credential before it is saved.
private struct AccountEditor: View {
    let account: MailAccount

    @Environment(AppModel.self) private var model
    @State private var draft: MailAccount
    @State private var error: String?
    @State private var warning: String?
    @State private var task: Task<Void, Never>?
    @State private var isReauthenticating = false
    @State private var isNotifying: Bool

    init(account: MailAccount) {
        self.account = account
        _draft = State(initialValue: account)
        _isNotifying = State(initialValue: !MailNotifier.isMuted(account.id))
    }

    /// Saved right away, apart from the account fields that Save verifies.
    private var notifies: Binding<Bool> {
        Binding(get: { isNotifying }, set: { value in
            isNotifying = value
            MailNotifier.setMuted(!value, for: account.id)
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Description", text: $draft.displayName)
                    TextField("Your Name", text: senderName, prompt: Text("Shown as the sender"))
                    if account.auth == .password {
                        TextField("Email Address", text: $draft.emailAddress)
                            .autocorrectionDisabled()
                        TextField("Username", text: $draft.username)
                            .autocorrectionDisabled()
                        LabeledContent("Password") {
                            Button("Change…") { isReauthenticating = true }
                        }
                    } else {
                        LabeledContent("Email Address", value: account.emailAddress)
                        LabeledContent("Sign-in") {
                            Button("Sign In Again…") { isReauthenticating = true }
                        }
                    }
                }
                Section {
                    Toggle("Notify About New Mail", isOn: notifies)
                }
                Section("Signature") {
                    TextField("Signature", text: signature, prompt: Text("None"), axis: .vertical)
                        .lineLimit(3...8)
                        .labelsHidden()
                }
                Section("Incoming Mail (IMAP)") {
                    ServerFields(
                        isIMAP: true, host: $draft.imap.host, port: $draft.imap.port, security: $draft.imap.security,
                        hostHint: MailServers.hostHint(forEmail: draft.emailAddress))
                }
                Section("Outgoing Mail (SMTP)") {
                    ServerFields(
                        isIMAP: false, host: $draft.smtp.host, port: $draft.smtp.port, security: $draft.smtp.security,
                        hostHint: MailServers.hostHint(forEmail: draft.emailAddress))
                }
            }
            .formStyle(.grouped)
            .disabled(task != nil)

            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
            }
            if let warning {
                AccountWarning(text: warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                if task != nil {
                    ProgressView().controlSize(.small)
                }
                Button("Revert") {
                    draft = account
                    error = nil
                }
                .disabled(!isChanged || task != nil)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isChanged || !isValid || task != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .sheet(isPresented: $isReauthenticating) {
            ReauthenticateSheet(account: account)
        }
    }

    private var senderName: Binding<String> {
        Binding(get: { draft.senderName ?? "" }, set: { draft.senderName = $0 })
    }

    private var signature: Binding<String> {
        Binding(get: { draft.signature ?? "" }, set: { draft.signature = $0 })
    }

    private var normalized: MailAccount {
        var result = draft
        let name = draft.senderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        result.senderName = name.isEmpty ? nil : name
        // Leading blank lines and trailing whitespace go; the signature's own lines stay.
        var signature = draft.signature ?? ""
        while signature.last?.isWhitespace == true { signature.removeLast() }
        while signature.first?.isNewline == true { signature.removeFirst() }
        result.signature = signature.isEmpty ? nil : signature
        result.displayName = draft.displayName.trimmingCharacters(in: .whitespaces)
        result.emailAddress = draft.emailAddress.trimmingCharacters(in: .whitespaces)
        result.username = draft.username.trimmingCharacters(in: .whitespaces)
        result.imap.host = draft.imap.host.trimmingCharacters(in: .whitespaces)
        result.smtp.host = draft.smtp.host.trimmingCharacters(in: .whitespaces)
        return result
    }

    private var isChanged: Bool { normalized != account }

    private var isValid: Bool {
        let value = normalized
        return !value.displayName.isEmpty && MailServers.isPlausibleEmail(value.emailAddress)
            && !value.username.isEmpty && !value.imap.host.isEmpty && !value.smtp.host.isEmpty
            && (1...65535).contains(value.imap.port) && (1...65535).contains(value.smtp.port)
    }

    private func save() {
        error = nil
        warning = nil
        let updated = normalized
        // Description, name and signature don't touch the servers; anything else is verified.
        var onlyDescription = account
        onlyDescription.displayName = updated.displayName
        onlyDescription.senderName = updated.senderName
        onlyDescription.signature = updated.signature
        let needsVerification = updated != onlyDescription
        task = Task {
            defer { task = nil }
            do {
                if needsVerification {
                    let credential = try await DefaultCredentialProvider(store: model.credentialStore)
                        .validCredential(for: updated)
                    warning = try await AccountVerifier.verify(updated, credential: credential)
                }
                try await model.update(updated)
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
