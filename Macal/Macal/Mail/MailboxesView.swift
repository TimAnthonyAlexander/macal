import MacalKit
import SwiftUI

/// Every account with its folder tree in a column, and the picked folder's message list and
/// reader next to it.
struct MailboxesView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("mailboxes.width") private var columnWidth = 230.0

    static let columnWidthRange = 180.0...360.0

    var body: some View {
        HStack(spacing: 0) {
            MailboxColumn()
                .frame(width: columnWidth)
                .overlay(alignment: .trailing) {
                    ResizeHandle(width: $columnWidth, range: Self.columnWidthRange)
                        .offset(x: ResizeHandle.thickness / 2)
                }
                .zIndex(1)

            Divider()

            Group {
                if let id = model.mailboxFolderID {
                    MailView(source: .folder(id))
                } else {
                    CalmMessage(title: "No Mailbox Selected")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The account sections with their collapsible folder trees.
private struct MailboxColumn: View {
    @Environment(AppModel.self) private var model
    @State private var collapsedAccounts: Set<UUID> = []

    var body: some View {
        List(selection: selection) {
            ForEach(model.accounts) { account in
                Section(isExpanded: expanded(account.id)) {
                    OutlineGroup(FolderTree.build(model.foldersByAccount[account.id] ?? []), children: \.children) { node in
                        FolderRow(node: node, unseenCount: model.unseenCounts[node.id] ?? 0)
                    }
                } header: {
                    AccountHeader(account: account, state: model.syncStates[account.id])
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    private var selection: Binding<String?> {
        Binding(
            get: { model.mailboxFolderID },
            set: { newValue in
                if let newValue { model.mailboxFolderID = newValue }
            }
        )
    }

    private func expanded(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { !collapsedAccounts.contains(id) },
            set: { isExpanded in
                if isExpanded { collapsedAccounts.remove(id) } else { collapsedAccounts.insert(id) }
            }
        )
    }
}

private struct FolderRow: View {
    let node: FolderNode
    let unseenCount: Int

    var body: some View {
        if node.isSelectable {
            label
                .badge(unseenCount)
                .tag(node.id)
        } else {
            label
                .foregroundStyle(.secondary)
        }
    }

    private var label: some View {
        Label(node.title, systemImage: node.symbol)
            .lineLimit(1)
    }
}

/// Account name, plus its sync state only when it matters.
private struct AccountHeader: View {
    @Environment(AppModel.self) private var model
    let account: MailAccount
    let state: AccountSyncState?

    var body: some View {
        HStack(spacing: 6) {
            Text(account.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(account.emailAddress)
            Spacer(minLength: 4)
            switch state {
            case .syncing:
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Syncing")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .help(message)
                    .accessibilityLabel("Sync failed: \(message)")
            case .needsAuthentication:
                Button(account.auth == .microsoftOAuth ? "Sign In Again" : "Enter Password") {
                    model.reauthenticationAccount = account
                }
                .buttonStyle(.link)
                .font(.caption)
            case .idle, nil:
                EmptyView()
            }
        }
    }
}
