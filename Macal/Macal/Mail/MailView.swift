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
    static let searchDebounce = Duration.milliseconds(60)
    static let serverSearchDelay = Duration.milliseconds(700)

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
        .task(id: controller.listSource(for: source)) {
            let shown = controller.listSource(for: source)
            if case .search = shown {
                // Typing restarts this task: a short pause before querying, and a stale
                // query is cancelled before it runs.
                try? await Task.sleep(for: Self.searchDebounce)
                guard !Task.isCancelled else { return }
            }
            controller.model = model
            controller.selection = []
            controller.list.show(shown, library: model.library, sync: model.sync) { [model, shown] in
                switch shown {
                case .folder(let id): [id]
                case .role(let role): model.folders(role: role).map(\.id)
                case .search: []
                }
            }
            if case .search = shown {
                // The server is asked once typing pauses.
                try? await Task.sleep(for: Self.serverSearchDelay)
                guard !Task.isCancelled else { return }
                controller.list.searchServer()
            }
        }
        .onChange(of: source) {
            controller.endSearch()
            beginPendingSearch()
        }
        .onChange(of: model.pendingMessage, initial: true) {
            beginPendingSearch()
        }
        .onDisappear {
            controller.stop()
            model.isLoadingOlderMail = false
        }
        .onChange(of: controller.list.isLoadingOlder) { _, loading in
            model.isLoadingOlderMail = loading
        }
        .onChange(of: controller.list.messages) {
            // Keeps flags and other fields of the selection current.
            controller.listChanged()
            selectPendingMessage()
        }
        .onChange(of: model.outboxNotice) { _, notice in
            if let notice { controller.showBanner(notice.text) }
        }
    }

    /// Shows the palette's search in this folder when the pending message lives here.
    private func beginPendingSearch() {
        guard let pending = model.pendingMessage, source == .folder(pending.folderID) else { return }
        if pending.searchesFirst {
            controller.isSearchActive = true
            controller.searchText = pending.query
        }
        selectPendingMessage()
    }

    /// Selects the pending message once listed. A message opened without a search that is not
    /// among the loaded rows is searched for instead.
    private func selectPendingMessage() {
        guard let pending = model.pendingMessage, source == .folder(pending.folderID) else { return }
        guard controller.list.messages.contains(where: { $0.id == pending.messageID }) else {
            if !pending.searchesFirst, controller.list.hasLoaded, !controller.list.isSearch,
               !controller.isSearchActive, !pending.query.isEmpty {
                controller.isSearchActive = true
                controller.searchText = pending.query
            }
            return
        }
        controller.selection = [pending.messageID]
        model.pendingMessage = nil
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
        case .search:
            return "Search"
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
