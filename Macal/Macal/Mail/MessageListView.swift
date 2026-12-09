import MacalKit
import SwiftUI

struct MessageListView: View {
    let title: String
    @Bindable var controller: MailController
    let showsAccount: Bool
    @Binding var pageScroll: PageScrollRequest

    @Environment(AppModel.self) private var model
    @AppStorage("mail.unreadOnly") private var unreadOnly = false

    private var list: MessageListModel { controller.list }

    /// The rows shown. With "unread only" on, a selected message stays in the list after it
    /// is marked read, so opening a message does not make it vanish under the pointer.
    private var visibleMessages: [MessageSummary] {
        guard unreadOnly else { return list.messages }
        return list.messages.filter { !$0.flags.contains(.seen) || controller.selection.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                ListHeaderTitle(title: title, controller: controller)
                Button {
                    unreadOnly.toggle()
                } label: {
                    Image(systemName: unreadOnly
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease.circle")
                        .font(.title3)
                        .foregroundStyle(unreadOnly ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .buttonStyle(.borderless)
                .help(unreadOnly ? "Show All Messages" : "Show Unread Only")
                .accessibilityLabel(unreadOnly ? "Show All Messages" : "Show Unread Only")
            }
            .padding(.horizontal, 20)
            .padding(.top, model.isSidebarVisible ? 22 : 14)
            .padding(.bottom, 8)

            if list.hasLoaded && visibleMessages.isEmpty && !list.isSearch {
                CalmMessage(title: isSyncing
                    ? "Checking for Mail…"
                    : (unreadOnly ? "No Unread Messages" : "No Messages"))
            } else {
                messages
            }
        }
        // Unread-only filters the loaded window. Keep widening it over the cache until enough
        // unread rows show (or the cache is exhausted), so an older unread message is found.
        .task(id: UnreadFill(enabled: unreadOnly, loaded: list.messages.count, visible: visibleMessages.count)) {
            if unreadOnly, list.hasLoaded, visibleMessages.count < 30 { list.loadMoreCached() }
        }
        // The title sits in the toolbar band, level with the window buttons, instead of
        // leaving that band empty. With the sidebar hidden the toolbar buttons are over the
        // panel, so the list stays below the band then.
        .ignoresSafeArea(.container, edges: model.isSidebarVisible ? .top : [])
    }

    private var messages: some View {
        List(selection: $controller.selection) {
            let local = localRows
            ForEach(local) { message in
                row(message)
                .tag(message.id)
                .onAppear {
                    if message.id == local.last?.id { list.loadMore() }
                }
            }
            if list.isSearch {
                if list.hasLoaded && local.isEmpty {
                    Text("No Messages Found")
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
                ServerSearchSection(list: list, rows: serverRows, row: row)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        // Rows scrolled past the top must not draw behind the title.
        .clipped()
        .contextMenu(forSelectionType: String.self) { ids in
            if !ids.isEmpty {
                MessageContextMenu(controller: controller, ids: ids)
            }
        }
        .onKeyPress(.space, phases: .down) { press in
            guard controller.selection.count == 1 else { return .ignored }
            pageScroll.request(press.modifiers.contains(.shift) ? -1 : 1)
            return .handled
        }
    }

    /// The rows above the "On Server" section (all rows outside a search).
    private var localRows: [MessageSummary] {
        let server = Set(list.serverMessages.map(\.id))
        return server.isEmpty ? visibleMessages : visibleMessages.filter { !server.contains($0.id) }
    }

    private var serverRows: [MessageSummary] {
        let server = Set(list.serverMessages.map(\.id))
        return visibleMessages.filter { server.contains($0.id) }
    }

    private func row(_ message: MessageSummary) -> MessageRow {
        MessageRow(
            message: message,
            accountLabel: showsAccount
                ? model.account(withID: message.accountID).map { AccountLabel.short(for: $0.emailAddress) }
                : nil,
            highlightTerms: highlightTerms
        )
    }

    private var highlightTerms: [String] {
        guard case .search(let query) = list.source else { return [] }
        return query.parsed.highlightTerms
    }

    /// Only the accounts this list draws from count: an empty folder of one account must not
    /// say "Checking for Mail…" just because some other account happens to be syncing.
    private var isSyncing: Bool {
        switch list.source {
        case .folder(let id):
            guard let accountID = model.folder(withID: id)?.accountID else { return false }
            return model.syncStates[accountID] == .syncing
        case .role, .search, nil:
            return model.syncStates.values.contains(.syncing)
        }
    }
}

private struct UnreadFill: Equatable {
    let enabled: Bool
    let loaded: Int
    let visible: Int
}

struct MessageRow: View {
    let message: MessageSummary
    /// The short account label, e.g. "timal@gmail". Shown in unified mailboxes only.
    let accountLabel: String?
    /// Search words marked in the subject and preview.
    var highlightTerms: [String] = []

    /// `.increased` while the row is selected and drawn on the accent color.
    @Environment(\.backgroundProminence) private var prominence

    static let gutterWidth: CGFloat = 12

    private var isUnseen: Bool { !message.flags.contains(.seen) }
    private var isFlagged: Bool { message.flags.contains(.flagged) }
    private var isSelected: Bool { prominence == .increased }

    private var preview: String? {
        guard let text = message.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return text
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            gutter
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(sender)
                        .fontWeight(isUnseen ? .bold : .regular)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    // Gives way to the sender: a long domain truncates before the name does.
                    if let accountLabel {
                        Text(accountLabel)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if message.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Has attachments")
                    }
                    Text(MailDate.listLabel(for: message.date))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()
                }
                Text(SearchHighlight.attributed(
                    message.subject.isEmpty ? "No Subject" : message.subject, terms: highlightTerms, onAccent: isSelected))
                    .fontWeight(isUnseen ? .semibold : .regular)
                    .lineLimit(1)
                if let preview {
                    Text(SearchHighlight.attributed(preview, terms: highlightTerms, onAccent: isSelected))
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: false)
                        .padding(.top, 1)
                }
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .accessibilityValue([isUnseen ? "Unread" : nil, isFlagged ? "Flagged" : nil]
            .compactMap(\.self).joined(separator: ", "))
    }

    /// Always reserved, so read and unread rows line up: the unread dot, and below it the flag.
    private var gutter: some View {
        VStack(spacing: 5) {
            Circle()
                .fill(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                .frame(width: 8, height: 8)
                .opacity(isUnseen ? 1 : 0)
                // Centers the dot on the sender's x-height.
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            if isFlagged {
                Image(systemName: "flag.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.orange))
            }
        }
        .frame(width: Self.gutterWidth)
        .accessibilityHidden(true)
    }

    private var sender: String {
        guard let first = message.from.first else { return "No Sender" }
        if let name = first.name, !name.isEmpty { return name }
        return first.address
    }
}

enum MailDate {
    /// Time for today, weekday for earlier this week, short date otherwise.
    static func listLabel(for date: Date, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if date < now, calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// Full date and time for the reader header.
    static func headerLabel(for date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
