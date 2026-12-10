import Foundation
import MacalKit
import Observation
import SwiftUI

/// The open message list, what is selected in it, and the actions on the selection.
/// One per `MailView`; menu commands reach it as a focused scene value.
@MainActor
@Observable
final class MailController {
    struct Banner: Equatable {
        let id = UUID()
        let text: String
    }

    let list = MessageListModel()

    /// "Unread only" from the list's filter button, mirrored here so the next selection
    /// after a move stays among the rows that are shown.
    var unreadOnly = false

    /// The rows shown. With "unread only" on, a selected message stays in the list after it
    /// is marked read, so opening a message does not make it vanish under the pointer.
    var visibleMessages: [MessageSummary] {
        guard unreadOnly else { return list.messages }
        return list.messages.filter { !$0.flags.contains(.seen) || selection.contains($0.id) }
    }

    var selection: Set<String> = [] {
        didSet {
            guard selection != oldValue else { return }
            refreshSelectedMessages()
            markOpenedRead()
        }
    }

    /// The selected messages in list order. A message stays here while selected even when
    /// its row leaves the loaded window of the list.
    private(set) var selectedMessages: [MessageSummary] = []
    /// A failed action, shown briefly at the bottom of the panel.
    private(set) var banner: Banner?

    /// The text of the list's search field.
    var searchText = ""
    /// The search field replaces the list title.
    var isSearchActive = false
    /// Bumped to move the keyboard focus into the search field.
    private(set) var searchFocusRequest = 0

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    static let bannerDuration = Duration.seconds(6)

    /// The one selected message, if exactly one is selected.
    var single: MessageSummary? {
        selectedMessages.count == 1 ? selectedMessages.first : nil
    }

    func stop() {
        bannerTask?.cancel()
        list.stop()
    }

    /// Call when the list's messages change, to keep flags of the selection current.
    func listChanged() {
        refreshSelectedMessages()
    }

    // MARK: Targets

    /// The messages an action applies to: the given rows (a context menu's), else the selection.
    func messages(_ ids: Set<String>? = nil) -> [MessageSummary] {
        guard let ids else { return selectedMessages }
        let loaded = list.messages.filter { ids.contains($0.id) }
        let missing = selectedMessages.filter { ids.contains($0.id) && !loaded.contains($0) }
        return loaded + missing
    }

    func single(_ ids: Set<String>?) -> MessageSummary? {
        let messages = messages(ids)
        return messages.count == 1 ? messages.first : nil
    }

    // MARK: Actions

    func canPerform(_ action: MessageAction, on ids: Set<String>? = nil) -> Bool {
        guard let actions = model?.actions else { return false }
        return messages(ids).contains { actions.canPerform(action, on: $0) }
    }

    func perform(_ action: MessageAction, on ids: Set<String>? = nil) {
        guard let actions = model?.actions else { return }
        let targets = messages(ids).filter { actions.canPerform(action, on: $0) }
        guard !targets.isEmpty else { return }
        if action.removesFromList {
            selectNext(afterRemoving: Set(targets.map(\.id)))
        }
        run(action, on: targets)
    }

    /// Mark as Read when any target is unread, otherwise Mark as Unread (Apple Mail's ⇧⌘U).
    func readToggleAction(on ids: Set<String>? = nil) -> MessageAction {
        messages(ids).contains { !$0.flags.contains(.seen) } ? .markRead : .markUnread
    }

    /// Flag when any target is unflagged, otherwise Unflag.
    func flagToggleAction(on ids: Set<String>? = nil) -> MessageAction {
        messages(ids).contains { !$0.flags.contains(.flagged) } ? .flag : .unflag
    }

    func toggleRead(on ids: Set<String>? = nil) {
        perform(readToggleAction(on: ids), on: ids)
    }

    func toggleFlag(on ids: Set<String>? = nil) {
        perform(flagToggleAction(on: ids), on: ids)
    }

    func dismissBanner() {
        bannerTask?.cancel()
        banner = nil
    }

    // MARK: Search

    /// Shows the search field and focuses it (⌥⌘F).
    func beginSearch() {
        isSearchActive = true
        searchFocusRequest += 1
    }

    /// Clears the search and brings the title back (Esc).
    func endSearch() {
        searchText = ""
        isSearchActive = false
    }

    /// What the list shows for `source`: search results while the field has text.
    func listSource(for source: MessageListModel.Source) -> MessageListModel.Source {
        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSearchActive, !text.isEmpty else { return source }
        let scope: SearchScope =
            switch source {
            case .role(let role): .role(role)
            case .folder(let id): .folder(id)
            case .search(let query): query.scope
            }
        return .search(SearchQuery(searchText, scope: scope))
    }

    // MARK: Private

    private func run(_ action: MessageAction, on messages: [MessageSummary]) {
        guard let actions = model?.actions else { return }
        Task { [weak self] in
            do {
                try await actions.perform(action, on: messages)
            } catch is CancellationError {
            } catch {
                self?.showBanner(error.localizedDescription)
            }
        }
    }

    func showBanner(_ text: String) {
        bannerTask?.cancel()
        banner = Banner(text: text)
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.bannerDuration)
            guard !Task.isCancelled else { return }
            self?.banner = nil
        }
    }

    private func refreshSelectedMessages() {
        let loaded = list.messages.filter { selection.contains($0.id) }
        let loadedIDs = Set(loaded.map(\.id))
        let kept = selectedMessages.filter { selection.contains($0.id) && !loadedIDs.contains($0.id) }
        let result = loaded + kept
        if result != selectedMessages { selectedMessages = result }
    }

    /// Apple Mail behavior: after moving the selected messages away, select the message
    /// below them, or above when they were last.
    private func selectNext(afterRemoving removed: Set<String>) {
        guard !selection.isDisjoint(with: removed) else { return }
        let messages = visibleMessages
        guard let last = messages.lastIndex(where: { removed.contains($0.id) }) else {
            selection.subtract(removed)
            return
        }
        let below = messages[(last + 1)...].first { !removed.contains($0.id) }
        let above = messages[..<last].last { !removed.contains($0.id) }
        if let next = below ?? above {
            selection = [next.id]
        } else {
            selection = []
        }
    }

    /// Marks a single selected unread message read as soon as it is opened.
    private func markOpenedRead() {
        guard let message = single, !message.flags.contains(.seen),
              model?.actions.canPerform(.markRead, on: message) == true
        else { return }
        run(.markRead, on: [message])
    }
}

extension MessageAction {
    /// Whether the messages leave the list they are shown in.
    var removesFromList: Bool {
        switch self {
        case .archive, .moveToTrash, .moveToJunk, .moveToInbox, .move: true
        case .markRead, .markUnread, .flag, .unflag: false
        }
    }
}

extension FocusedValues {
    /// The mail list of the key main window.
    @Entry var mailController: MailController?
    /// The key compose window.
    @Entry var composeModel: ComposeModel?
    /// Send and Delete Draft of the key compose window.
    @Entry var composeActions: ComposeActions?
}
