import AppKit
import MacalKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// `.macalaccounts`, declared in the app's Info.plist (`Macal-Info.plist`).
    static let macalAccounts = UTType(exportedAs: "de.timanthonyalexander.macal.accounts")
}

extension AppModel {
    /// The accounts with their Keychain credentials and send transport, for an export file.
    func transferredAccounts(_ ids: Set<UUID>) async throws -> [TransferredAccount] {
        let transport = outbox as? any MailSendTransportSettings
        var result: [TransferredAccount] = []
        for account in accounts where ids.contains(account.id) {
            guard let credential = try credentialStore.credential(for: account.id) else {
                throw MissingCredentialError(email: account.emailAddress)
            }
            var usesGraph = false
            if account.auth == .microsoftOAuth, let transport {
                usesGraph = await transport.sendsThroughMicrosoftGraph(accountID: account.id)
            }
            result.append(TransferredAccount(account: account, credential: credential, sendsThroughMicrosoftGraph: usesGraph))
        }
        return result
    }

    /// Adds accounts from an export file without contacting their servers. Accounts already
    /// in Macal are skipped; a taken ID is replaced. A credential that no longer works is
    /// asked for again by the reauthentication sheet once sync fails.
    func addTransferred(_ entries: [TransferredAccount]) async throws {
        let transport = outbox as? any MailSendTransportSettings
        for entry in AccountTransfer.accountsToAdd(entries, existing: accounts) {
            try await add(entry.account, credential: entry.credential)
            if entry.account.auth == .microsoftOAuth && entry.sendsThroughMicrosoftGraph {
                try? await transport?.setSendsThroughMicrosoftGraph(accountID: entry.account.id)
            }
        }
    }
}

struct MissingCredentialError: LocalizedError {
    let email: String
    var errorDescription: String? { "No password or sign-in for \(email) is stored on this Mac." }
}

/// A red line directly under the field it is about.
private struct FieldError: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.red)
    }
}

// MARK: - Export

/// Picks accounts and a passphrase, then saves them with their credentials to a file the
/// user chooses.
struct ExportAccountsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs: Set<UUID> = []
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var problem: AccountTransfer.PassphraseProblem?
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        AccountSheetPage(
            title: "Export Accounts",
            subtitle: "Anyone with this file and its passphrase can read your mail.",
            error: error,
            isWorking: task != nil
        ) {
            Form {
                Section {
                    ForEach(model.accounts) { account in
                        Toggle(isOn: selection(account.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.displayName)
                                Text(account.emailAddress)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                Section {
                    SecureField("Passphrase", text: $passphrase)
                    if problem == .tooShort {
                        FieldError(text: "Use at least \(AccountTransfer.minimumPassphraseLength) characters.")
                    }
                    SecureField("Confirm Passphrase", text: $confirmation)
                    if problem == .mismatch {
                        FieldError(text: "The passphrases don’t match.")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 220, idealHeight: 380, maxHeight: 420)
            .disabled(task != nil)
        } leading: {
            Button("Cancel", role: .cancel) {
                task?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        } trailing: {
            Button("Export…", action: export)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedIDs.isEmpty || task != nil)
        }
        .frame(width: 460)
        .onAppear { selectedIDs = Set(model.accounts.map(\.id)) }
        .onChange(of: passphrase) { problem = nil }
        .onChange(of: confirmation) { problem = nil }
    }

    private func selection(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { selectedIDs.contains(id) },
            set: { isOn in
                if isOn { selectedIDs.insert(id) } else { selectedIDs.remove(id) }
            }
        )
    }

    private func export() {
        error = nil
        if let problem = AccountTransfer.passphraseProblem(passphrase, confirmation: confirmation) {
            self.problem = problem
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.macalAccounts]
        panel.nameFieldStringValue = "Macal Accounts.\(AccountTransferFile.fileExtension)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let ids = selectedIDs
        let passphrase = passphrase
        task = Task {
            defer { task = nil }
            do {
                let entries = try await model.transferredAccounts(ids)
                try await Task.detached {
                    try AccountTransferFile.seal(entries, passphrase: passphrase).write(to: url, options: .atomic)
                }.value
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Import

/// A file picked for import, read up to the passphrase.
struct AccountFileRequest: Identifiable {
    let id = UUID()
    let file: AccountTransferFile?
    let error: String?

    /// Reads the file the user chose. Unreadable files carry the reason instead.
    static func read(_ url: URL) -> AccountFileRequest {
        do {
            let file = try AccountTransferFile.open(try Data(contentsOf: url))
            return AccountFileRequest(file: file, error: nil)
        } catch {
            return AccountFileRequest(file: nil, error: error.localizedDescription)
        }
    }

    /// Asks for a `.macalaccounts` file; nil when the user cancels.
    static func choose() -> AccountFileRequest? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.macalAccounts]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return read(url)
    }
}

/// Unlocks an export file with its passphrase, then adds the chosen accounts.
struct ImportAccountsFileSheet: View {
    let request: AccountFileRequest

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var passphraseError: String?
    @State private var entries: [TransferredAccount]?
    /// Indexes into `entries`.
    @State private var selected: Set<Int> = []
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        AccountSheetPage(title: "Import Accounts", subtitle: subtitle, error: error, isWorking: task != nil) {
            content
        } leading: {
            if request.file != nil {
                Button("Cancel", role: .cancel) {
                    task?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        } trailing: {
            trailingButton
        }
        .frame(width: 460)
    }

    private var subtitle: String? {
        guard request.file != nil else { return nil }
        return entries == nil ? "Enter the passphrase the file was exported with." : nil
    }

    @ViewBuilder
    private var content: some View {
        if let message = request.error {
            Text(message)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(20)
        } else if let entries {
            if entries.isEmpty {
                Text("This file has no accounts.")
                    .foregroundStyle(.secondary)
                    .padding(20)
            } else {
                Form {
                    Section {
                        ForEach(entries.indices, id: \.self) { index in
                            row(entries[index], index: index)
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(minHeight: 160, idealHeight: 340, maxHeight: 420)
                .disabled(task != nil)
            }
        } else {
            Form {
                Section {
                    SecureField("Passphrase", text: $passphrase)
                        .onSubmit(unlock)
                    if let passphraseError {
                        FieldError(text: passphraseError)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(task != nil)
            .onChange(of: passphrase) { passphraseError = nil }
        }
    }

    private func row(_ entry: TransferredAccount, index: Int) -> some View {
        let isPresent = AccountTransfer.isAlreadyPresent(entry.account, in: model.accounts)
        return Toggle(isOn: selection(index, isPresent: isPresent)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.account.displayName)
                Text(isPresent ? "\(entry.account.emailAddress) · Already in Macal" : entry.account.emailAddress)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(isPresent)
    }

    private func selection(_ index: Int, isPresent: Bool) -> Binding<Bool> {
        Binding(
            get: { !isPresent && selected.contains(index) },
            set: { isOn in
                if isOn { selected.insert(index) } else { selected.remove(index) }
            }
        )
    }

    @ViewBuilder
    private var trailingButton: some View {
        if request.file == nil {
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        } else if let entries {
            let count = chosen(from: entries).count
            Button(count > 1 ? "Add \(count) Accounts" : "Add Account", action: add)
                .keyboardShortcut(.defaultAction)
                .disabled(count == 0 || task != nil)
        } else {
            Button("Continue", action: unlock)
                .keyboardShortcut(.defaultAction)
                .disabled(passphrase.isEmpty || task != nil)
        }
    }

    private func chosen(from entries: [TransferredAccount]) -> [TransferredAccount] {
        entries.indices
            .filter { selected.contains($0) && !AccountTransfer.isAlreadyPresent(entries[$0].account, in: model.accounts) }
            .map { entries[$0] }
    }

    private func unlock() {
        guard let file = request.file, !passphrase.isEmpty, task == nil else { return }
        passphraseError = nil
        let passphrase = passphrase
        task = Task {
            defer { task = nil }
            let result = await Task.detached { Result { try file.accounts(passphrase: passphrase) } }.value
            switch result {
            case .success(let accounts):
                self.passphrase = ""
                selected = Set(accounts.indices.filter {
                    !AccountTransfer.isAlreadyPresent(accounts[$0].account, in: model.accounts)
                })
                entries = accounts
            case .failure(let error):
                passphraseError = error.localizedDescription
            }
        }
    }

    private func add() {
        guard let entries else { return }
        let accounts = chosen(from: entries)
        error = nil
        task = Task {
            defer { task = nil }
            do {
                try await model.addTransferred(accounts)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
