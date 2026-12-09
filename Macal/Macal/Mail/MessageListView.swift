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
                Text(title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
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

            if list.hasLoaded && visibleMessages.isEmpty {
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
            ForEach(visibleMessages) { message in
                MessageRow(
                    message: message,
                    accountName: showsAccount ? model.account(withID: message.accountID)?.displayName : nil
                )
                .tag(message.id)
                .onAppear {
                    if message.id == visibleMessages.last?.id { list.loadMore() }
                }
            }
            if list.isLoadingOlder {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .accessibilityLabel("Loading older messages")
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

    /// Only the accounts this list draws from count: an empty folder of one account must not
    /// say "Checking for Mail…" just because some other account happens to be syncing.
    private var isSyncing: Bool {
        switch list.source {
        case .folder(let id):
            guard let accountID = model.folder(withID: id)?.accountID else { return false }
            return model.syncStates[accountID] == .syncing
        case .role, nil:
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
    /// Shown in the unified inbox only.
    let accountName: String?

    private var isUnseen: Bool { !message.flags.contains(.seen) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(sender)
                    .fontWeight(isUnseen ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(MailDate.listLabel(for: message.date))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message.subject.isEmpty ? "No Subject" : message.subject)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if message.flags.contains(.flagged) {
                    Image(systemName: "flag.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Flagged")
                }
                if message.hasAttachments {
                    Image(systemName: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Has attachments")
                }
                if let accountName {
                    Text(accountName)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isUnseen ? "Unread" : "")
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
