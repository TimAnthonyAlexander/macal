import AppKit
import MacalKit
import SwiftUI
import UniformTypeIdentifiers

/// Send and Delete Draft of the key compose window, for the Message menu.
struct ComposeActions {
    let send: () -> Void
    let deleteDraft: () -> Void
}

/// A window for writing one message: From, To, Cc, Bcc, Subject, the rich text body, the
/// quoted original, and attachments. Drafts are saved as you write; Send hands the message
/// to the Undo Send queue and closes the window.
struct ComposeWindow: View {
    static let sceneID = "compose"

    /// The window's value; its request is registered in `AppModel`.
    let id: UUID?

    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var compose = ComposeModel()
    @State private var editor = RichTextController()
    @State private var hostWindow = WindowReference()
    @State private var isImporting = false
    @State private var isDropTargeted = false
    @State private var showsAvailability = false
    @State private var focusRequests = RecipientFocusRequests()
    @FocusState private var isSubjectFocused: Bool
    @AppStorage("compose.showsFormatBar") private var showsFormatBar = false

    var body: some View {
        @Bindable var editor = editor
        VStack(spacing: 0) {
            if let error = compose.error {
                errorBar(error)
                Divider()
            }
            Group {
                fields
                if showsFormatBar, compose.phase != .loading {
                    Divider()
                    FormatBar(controller: editor)
                }
                Divider()
                content
                if !compose.attachments.isEmpty {
                    Divider()
                    attachmentList
                }
            }
            .disabled(!compose.isEditable)
            if let draftError = compose.draftError {
                Divider()
                draftErrorLine(draftError)
            }
        }
        .frame(minWidth: 520, minHeight: 360)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(compose.kind.title)
        .toolbar { toolbarContent }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): compose.attach(urls)
            case .failure(let error): compose.error = error.localizedDescription
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard compose.isEditable, !files.isEmpty else { return false }
            compose.attach(files)
            return true
        } isTargeted: { isDropTargeted = $0 && compose.isEditable }
        .sheet(item: $editor.linkRequest) { request in
            LinkSheet(request: request, controller: editor)
        }
        .focusedSceneValue(\.composeModel, compose)
        .focusedSceneValue(\.composeActions, ComposeActions(send: send, deleteDraft: deleteDraft))
        .background {
            WindowCloseGuard(compose: compose, reference: hostWindow)
        }
        .task { await load() }
        .onDisappear {
            if let id { model.composeWindowClosed(id) }
        }
    }

    // MARK: Fields

    private var fields: some View {
        @Bindable var compose = compose
        return VStack(spacing: 0) {
            row("From") {
                // A plain menu that reads like the other fields, not a bordered pop-up button.
                Menu {
                    Picker("From", selection: $compose.accountID) {
                        ForEach(model.accounts) { account in
                            Text(Self.fromLabel(account)).tag(Optional(account.id))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    HStack(spacing: 4) {
                        Text(model.accounts.first { $0.id == compose.accountID }.map(Self.fromLabel) ?? "Choose Account")
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                Spacer(minLength: 0)
            }
            Divider().padding(.leading, 16)
            row("To") {
                RecipientField(
                    recipients: $compose.to, text: $compose.toText,
                    focusRequest: focusRequests.to, accessibilityLabel: "To")
                if !compose.showsCopyFields {
                    Button("Cc/Bcc") {
                        compose.showsCopyFields = true
                        focusRequests.cc &+= 1
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help("Show Cc and Bcc")
                }
            }
            if compose.showsCopyFields {
                Divider().padding(.leading, 16)
                row("Cc") {
                    RecipientField(
                        recipients: $compose.cc, text: $compose.ccText,
                        focusRequest: focusRequests.cc, accessibilityLabel: "Cc")
                }
                Divider().padding(.leading, 16)
                row("Bcc") {
                    RecipientField(
                        recipients: $compose.bcc, text: $compose.bccText,
                        focusRequest: focusRequests.bcc, accessibilityLabel: "Bcc")
                }
            }
            Divider().padding(.leading, 16)
            row("Subject") {
                TextField("Subject", text: $compose.subject)
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .focused($isSubjectFocused)
            }
        }
    }

    /// "Name – address" like Apple Mail, or the address alone without a name.
    private static func fromLabel(_ account: MailAccount) -> String {
        guard let name = account.fromAddress.name else { return account.emailAddress }
        return "\(name) – \(account.emailAddress)"
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            content()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: Body

    @ViewBuilder
    private var content: some View {
        switch compose.phase {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failedToLoad(let message):
            CalmMessage(title: "Couldn’t Prepare the Message", detail: message)
        case .editing, .queued:
            RichTextEditor(
                controller: editor,
                text: compose.body,
                revision: compose.bodyRevision,
                quoted: compose.quoted,
                isEditable: compose.isEditable,
                onChange: { compose.bodyEdited($0) },
                onRemoveQuote: { compose.quoted = nil },
                onDropFiles: { compose.attach($0) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Attachments

    private var attachmentList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(compose.attachments) { attachment in
                    HStack(spacing: 8) {
                        Image(nsImage: icon(for: attachment))
                            .resizable()
                            .frame(width: 20, height: 20)
                        Text(attachment.filename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(attachment.data.count.formatted(.byteCount(style: .file)))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Spacer(minLength: 0)
                        Button {
                            compose.removeAttachment(attachment.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tertiary)
                        .help("Remove Attachment")
                        .accessibilityLabel("Remove \(attachment.filename)")
                    }
                    .padding(.vertical, 3)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .frame(height: min(CGFloat(compose.attachments.count) * 26 + 16, 150))
    }

    private func icon(for attachment: ComposeAttachment) -> NSImage {
        let type = UTType(filenameExtension: (attachment.filename as NSString).pathExtension)
            ?? UTType(mimeType: attachment.mimeType) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }

    // MARK: Toolbar and errors

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: $showsFormatBar) {
                Label("Format", systemImage: "textformat")
            }
            .help(showsFormatBar ? "Hide Format Bar" : "Show Format Bar")
            .disabled(!compose.isEditable)

            Button {
                isImporting = true
            } label: {
                Label("Attach Files", systemImage: "paperclip")
            }
            .keyboardShortcut("a", modifiers: [.shift, .command])
            .help("Attach Files… (⇧⌘A)")
            .disabled(!compose.isEditable)

            Button {
                showsAvailability = true
            } label: {
                Label("Insert Availability", systemImage: "calendar.badge.clock")
            }
            .keyboardShortcut("a", modifiers: [.option, .command])
            .help("Insert Availability (⌥⌘A)")
            .disabled(!compose.isEditable || compose.phase != .editing)
            .popover(isPresented: $showsAvailability, arrowEdge: .bottom) {
                AvailabilityPicker(store: model.calendarStore) { editor.insertLines($0) }
            }

            Menu {
                Button("Delete Draft", role: .destructive, action: deleteDraft)
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            .help("More")
            .disabled(!compose.isEditable)
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button(action: send) {
                Label("Send", systemImage: "arrow.up")
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Send (⌘↩ or ⇧⌘D)")
            .disabled(!compose.canSend)
        }
    }

    private func errorBar(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                compose.error = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Dismiss")
            .accessibilityLabel("Dismiss Error")
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func draftErrorLine(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
            Text("Draft not saved: \(message)")
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(message)
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    // MARK: Actions

    private func load() async {
        guard compose.phase == .loading else { return }
        let request = id.flatMap { model.composeRequest(for: $0) }
            ?? .new(accountID: model.defaultComposeAccountID())
        if case .restored(let restored) = request {
            compose = restored
        } else {
            await compose.load(request, app: model)
        }
        if let id { model.composeWindowOpened(id, model: compose) }
        guard compose.phase == .editing else { return }
        // Give the editor a moment to exist before moving focus into it.
        try? await Task.sleep(for: .milliseconds(50))
        if compose.isReply || !compose.to.isEmpty {
            editor.focusAtStart()
        } else {
            focusRequests.to &+= 1
        }
    }

    private func send() {
        // Ends editing in a recipient field, which turns its typed text into tokens.
        hostWindow.window?.makeFirstResponder(nil)
        guard let (message, accountID) = compose.prepareToSend() else { return }
        model.sending.enqueue(compose, message: message, accountID: accountID)
        dismissWindow()
    }

    private func deleteDraft() {
        guard compose.isEditable else { return }
        compose.discard()
        dismissWindow()
    }
}

/// Bumped to move focus into a recipient field.
struct RecipientFocusRequests {
    var to = 0
    var cc = 0
    var bcc = 0
}

/// The compose window's NSWindow, filled in by `WindowCloseGuard`.
final class WindowReference {
    weak var window: NSWindow?
}

/// Saves the draft when a compose window with changes closes, then closes it. If saving
/// fails, asks whether to discard instead. Wraps the window's own delegate so SwiftUI keeps
/// receiving every other delegate call.
struct WindowCloseGuard: NSViewRepresentable {
    let compose: ComposeModel
    let reference: WindowReference

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> GuardView {
        let view = GuardView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ view: GuardView, context: Context) {
        context.coordinator.compose = compose
        context.coordinator.reference = reference
        context.coordinator.install(on: view.window)
    }

    final class GuardView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.install(on: window)
        }
    }

    final class Coordinator: NSObject, NSWindowDelegate {
        var compose: ComposeModel?
        var reference: WindowReference?
        private weak var original: NSWindowDelegate?
        private var isClosingForGood = false
        private var isSaving = false

        func install(on window: NSWindow?) {
            reference?.window = window
            guard let window, window.delegate !== self else { return }
            original = window.delegate
            window.delegate = self
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (original?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : nil
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard !isClosingForGood, let compose, compose.isEditable, compose.needsSave else {
                return original?.windowShouldClose?(sender) ?? true
            }
            guard !isSaving else { return false }
            // Close right away for the user; the window comes back only if saving fails.
            isSaving = true
            sender.orderOut(nil)
            Task { @MainActor [weak self, weak sender] in
                let saved = await compose.saveDraft()
                guard let self, let sender else { return }
                isSaving = false
                if saved {
                    closeForGood(sender)
                } else {
                    sender.makeKeyAndOrderFront(nil)
                    askToDiscard(sender, compose: compose)
                }
            }
            return false
        }

        private func closeForGood(_ window: NSWindow) {
            isClosingForGood = true
            window.close()
        }

        private func askToDiscard(_ window: NSWindow, compose: ComposeModel) {
            let alert = NSAlert()
            alert.messageText = "Discard this message?"
            alert.informativeText = "Macal couldn’t save it as a draft: \(compose.draftError ?? "unknown error")"
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Cancel")
            alert.buttons.first?.hasDestructiveAction = true
            alert.beginSheetModal(for: window) { [weak self, weak window] response in
                guard response == .alertFirstButtonReturn, let self, let window else { return }
                compose.discard()
                closeForGood(window)
            }
        }
    }
}
