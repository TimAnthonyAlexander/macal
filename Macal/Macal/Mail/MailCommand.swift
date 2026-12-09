import MacalKit
import SwiftUI

/// The message actions, defined once for the reader's buttons, the list's context menu
/// and the Message menu. Shortcuts follow Apple Mail.
enum MailCommand: CaseIterable {
    case reply, replyAll, forward
    case archive, trash, junk
    case flag, read

    static let respond: [MailCommand] = [.reply, .replyAll, .forward]
    static let move: [MailCommand] = [.archive, .trash, .junk]
    static let mark: [MailCommand] = [.flag, .read]

    var draftKind: DraftKind? {
        switch self {
        case .reply: .reply
        case .replyAll: .replyAll
        case .forward: .forward
        default: nil
        }
    }

    func title(_ controller: MailController?, on ids: Set<String>? = nil) -> String {
        switch self {
        case .reply: "Reply"
        case .replyAll: "Reply All"
        case .forward: "Forward"
        case .archive: "Archive"
        case .trash: "Move to Trash"
        case .junk: "Move to Junk"
        case .flag: controller?.flagToggleAction(on: ids) == .unflag ? "Unflag" : "Flag"
        case .read: controller?.readToggleAction(on: ids) == .markUnread ? "Mark as Unread" : "Mark as Read"
        }
    }

    func symbol(_ controller: MailController?, on ids: Set<String>? = nil) -> String {
        switch self {
        case .reply: "arrowshape.turn.up.left"
        case .replyAll: "arrowshape.turn.up.left.2"
        case .forward: "arrowshape.turn.up.right"
        case .archive: "archivebox"
        case .trash: "trash"
        case .junk: "xmark.bin"
        case .flag: controller?.flagToggleAction(on: ids) == .unflag ? "flag.fill" : "flag"
        case .read: controller?.readToggleAction(on: ids) == .markUnread ? "envelope.badge" : "envelope.open"
        }
    }

    var shortcut: KeyboardShortcut {
        switch self {
        case .reply: KeyboardShortcut("r", modifiers: .command)
        case .replyAll: KeyboardShortcut("r", modifiers: [.shift, .command])
        case .forward: KeyboardShortcut("f", modifiers: [.shift, .command])
        case .archive: KeyboardShortcut("a", modifiers: [.control, .command])
        case .trash: KeyboardShortcut(.delete, modifiers: [])
        case .junk: KeyboardShortcut("j", modifiers: [.shift, .command])
        case .flag: KeyboardShortcut("l", modifiers: [.shift, .command])
        case .read: KeyboardShortcut("u", modifiers: [.shift, .command])
        }
    }

    /// The shortcut as shown in tooltips.
    var shortcutLabel: String {
        switch self {
        case .reply: "⌘R"
        case .replyAll: "⇧⌘R"
        case .forward: "⇧⌘F"
        case .archive: "⌃⌘A"
        case .trash: "⌫"
        case .junk: "⇧⌘J"
        case .flag: "⇧⌘L"
        case .read: "⇧⌘U"
        }
    }

    func isEnabled(_ controller: MailController?, on ids: Set<String>? = nil) -> Bool {
        guard let controller else { return false }
        switch self {
        case .reply, .replyAll, .forward: return controller.single(ids) != nil
        case .archive: return controller.canPerform(.archive, on: ids)
        case .trash: return controller.canPerform(.moveToTrash, on: ids)
        case .junk: return controller.canPerform(.moveToJunk, on: ids)
        case .flag: return controller.canPerform(controller.flagToggleAction(on: ids), on: ids)
        case .read: return controller.canPerform(controller.readToggleAction(on: ids), on: ids)
        }
    }

    /// Runs the command. Reply and forward hand a compose request to `compose`.
    func run(_ controller: MailController, on ids: Set<String>? = nil, compose: (ComposeRequest) -> Void) {
        switch self {
        case .reply, .replyAll, .forward:
            if let kind = draftKind, let message = controller.single(ids) {
                compose(.draft(kind, of: message))
            }
        case .archive: controller.perform(.archive, on: ids)
        case .trash: controller.perform(.moveToTrash, on: ids)
        case .junk: controller.perform(.moveToJunk, on: ids)
        case .flag: controller.toggleFlag(on: ids)
        case .read: controller.toggleRead(on: ids)
        }
    }
}

extension OpenWindowAction {
    /// Opens a compose window for `request`.
    func compose(_ request: ComposeRequest, model: AppModel) {
        self(id: ComposeWindow.sceneID, value: model.registerCompose(request))
    }
}

/// The reader's row of icon buttons for the selection.
struct MessageActionBar: View {
    let controller: MailController
    var includesResponses = true

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 12) {
            if includesResponses {
                group(MailCommand.respond)
            }
            group(MailCommand.move)
            group(MailCommand.mark)
        }
        .fixedSize()
    }

    private func group(_ commands: [MailCommand]) -> some View {
        HStack(spacing: 0) {
            ForEach(commands, id: \.self) { command in
                let title = command.title(controller)
                Button {
                    command.run(controller) { openWindow.compose($0, model: model) }
                } label: {
                    Image(systemName: command.symbol(controller))
                        .font(.system(size: 14))
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(!command.isEnabled(controller))
                .help("\(title) (\(command.shortcutLabel))")
                .accessibilityLabel(title)
            }
        }
    }
}

/// The context menu of message list rows. `ids` are the rows it was opened on.
struct MessageContextMenu: View {
    let controller: MailController
    let ids: Set<String>

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if ids.count == 1 {
            buttons(MailCommand.respond)
            Divider()
        }
        buttons(MailCommand.move)
        Divider()
        buttons(MailCommand.mark)
    }

    private func buttons(_ commands: [MailCommand]) -> some View {
        ForEach(commands, id: \.self) { command in
            Button(command.title(controller, on: ids), systemImage: command.symbol(controller, on: ids)) {
                command.run(controller, on: ids) { openWindow.compose($0, model: model) }
            }
            .disabled(!command.isEnabled(controller, on: ids))
        }
    }
}

/// "N Messages Selected" with the actions that apply to all of them.
struct MultipleSelectionView: View {
    let controller: MailController

    var body: some View {
        VStack(spacing: 14) {
            Text("\(controller.selectedMessages.count) Messages Selected")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
            MessageActionBar(controller: controller, includesResponses: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A failed action's server message, quietly at the bottom of the panel. Click to dismiss.
struct ActionErrorBanner: View {
    let controller: MailController

    var body: some View {
        ZStack {
            if let banner = controller.banner {
                BannerCard {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Text(banner.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .onTapGesture { controller.dismissBanner() }
                .help("Click to Dismiss")
                .accessibilityAddTraits(.isStaticText)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .id(banner.id)
            }
        }
        .animation(.snappy(duration: 0.25), value: controller.banner)
    }
}

/// The quiet card at the bottom of the content panel used by every banner.
struct BannerCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 20)
            .padding(.bottom, 14)
    }
}
