import MacalKit
import SwiftUI

/// Everything mail shows behind one check: the error and no-account states, and the
/// Get New Mail and New Message toolbar buttons.
struct MailGate<Content: View>: View {
    @ViewBuilder var content: Content

    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let error = model.mailStoreError {
                CalmMessage(title: "Mail Unavailable", detail: error)
            } else if let error = model.accountsError {
                CalmMessage(title: "Accounts Unavailable", detail: error)
            } else if model.accounts.isEmpty {
                CalmMessage(
                    title: "No Mail Accounts",
                    detail: "Add an account to read your mail in Macal.",
                    actionTitle: "Add Account…"
                ) {
                    model.wantsAddAccount = true
                    openSettings()
                }
            } else {
                content
            }
        }
        .toolbar {
            if !model.accounts.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.refresh()
                    } label: {
                        Label("Get New Mail", systemImage: "arrow.clockwise")
                    }
                    .help("Get New Mail (⇧⌘N)")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openWindow.compose(.new(accountID: model.defaultComposeAccountID()), model: model)
                    } label: {
                        Label("New Message", systemImage: "square.and.pencil")
                    }
                    .help("New Message (⌘N)")
                }
            }
        }
    }
}

/// Message list and reader, side by side, for one role across all accounts or one folder.
struct MailView: View {
    let source: MessageListModel.Source

    @Environment(AppModel.self) private var model
    @AppStorage("mail.listWidth") private var listWidth = 340.0
    @State private var controller = MailController()
    @State private var pageScroll = PageScrollRequest()

    static let listWidthRange = 260.0...560.0

    var body: some View {
        HStack(spacing: 0) {
            MessageListView(
                title: title,
                controller: controller,
                showsAccount: isUnified && model.accounts.count > 1,
                pageScroll: $pageScroll
            )
            .frame(width: listWidth)
            .overlay(alignment: .trailing) {
                ResizeHandle(width: $listWidth, range: Self.listWidthRange)
                    .offset(x: ResizeHandle.thickness / 2)
            }
            .zIndex(1)

            Divider()

            Group {
                let selected = controller.selectedMessages
                if selected.count == 1, let message = selected.first {
                    ReaderView(message: message, controller: controller, pageScroll: pageScroll)
                        .id(message.id)
                } else if selected.count > 1 {
                    MultipleSelectionView(controller: controller)
                } else {
                    CalmMessage(title: controller.list.messages.isEmpty ? nil : "No Message Selected")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) {
            ActionErrorBanner(controller: controller)
        }
        .focusedSceneValue(\.mailController, controller)
        .task(id: source) {
            controller.model = model
            controller.selection = []
            controller.list.show(source, library: model.library, sync: model.sync) { [model, source] in
                switch source {
                case .folder(let id): [id]
                case .role(let role): model.folders(role: role).map(\.id)
                }
            }
        }
        .onDisappear { controller.stop() }
        .onChange(of: controller.list.messages) {
            // Keeps flags and other fields of the selection current.
            controller.listChanged()
        }
        .onChange(of: model.outboxNotice) { _, notice in
            if let notice { controller.showBanner(notice.text) }
        }
    }

    private var isUnified: Bool {
        if case .role = source { true } else { false }
    }

    private var title: String {
        switch source {
        case .role(let role):
            return SidebarSelection.allCases.first { $0.role == role }?.title ?? ""
        case .folder(let id):
            guard let folder = model.folder(withID: id) else { return "" }
            return FolderTree.title(for: folder)
        }
    }
}

/// Asks the reader to scroll by a page; `id` changes on every request.
struct PageScrollRequest: Equatable {
    var id = 0
    var direction = 1

    mutating func request(_ direction: Int) {
        id += 1
        self.direction = direction
    }
}

/// Centered, quiet text for empty and error states. No illustrations.
struct CalmMessage: View {
    var title: String?
    var detail: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 6) {
            if let title {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if let detail {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: 360)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
