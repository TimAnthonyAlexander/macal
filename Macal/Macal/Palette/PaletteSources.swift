import Foundation
import MacalKit
import SwiftUI

/// One row of the command palette.
struct PaletteItem: Identifiable {
    /// Stable across launches; recent use is stored under it.
    let id: String
    let title: String
    let symbol: String
    /// The shortcut as the menu bar shows it, on the right of the row.
    var shortcut: String?
    /// Extra text the item matches on, such as an account's address.
    var keywords: [String] = []
    /// A group heading shown above the item, such as "Messages". Nil items lead the list.
    var section: String?
    /// Whether running it counts toward recent use. Query results (dates, messages) do not.
    var recordsUse = true
    let run: () -> Void
}

/// What palette items act on: the app, the mail list in front, and the window actions.
struct PaletteContext {
    let model: AppModel
    let mail: MailController?
    let compose: (ComposeRequest) -> Void
    let openSettings: () -> Void
}

/// Feeds the palette. Fixed items are filtered and ranked by the palette (fuzzy match plus
/// recent use); results depend on the typed text and are shown as the source returns them.
protocol PaletteSource {
    func items(in context: PaletteContext) -> [PaletteItem]
    func results(for query: String, in context: PaletteContext) async -> [PaletteItem]
}

extension PaletteSource {
    func items(in context: PaletteContext) -> [PaletteItem] { [] }
    func results(for query: String, in context: PaletteContext) async -> [PaletteItem] { [] }
}

/// The Message menu's commands for the selection; disabled ones are left out.
struct MailCommandSource: PaletteSource {
    func items(in context: PaletteContext) -> [PaletteItem] {
        guard let mail = context.mail else { return [] }
        return MailCommand.allCases.filter { $0.isEnabled(mail) }.map { command in
            PaletteItem(
                id: "mail.\(command)", title: command.title(mail), symbol: command.symbol(mail),
                shortcut: command.shortcutLabel
            ) {
                command.run(mail, compose: context.compose)
            }
        }
    }
}

/// New Message, New Event, Get New Mail and Settings, when enabled.
struct AppCommandSource: PaletteSource {
    func items(in context: PaletteContext) -> [PaletteItem] {
        let model = context.model
        return AppCommand.allCases.filter { $0.isEnabled(model) }.map { command in
            PaletteItem(
                id: "app.\(command)", title: command.title, symbol: command.symbol,
                shortcut: command.shortcutLabel(model)
            ) {
                command.run(model, compose: context.compose, openSettings: context.openSettings)
            }
        }
    }
}

/// The sidebar items, with the ⌘-number shortcuts of the View menu, and every folder of
/// every account as "Go to <account> › <folder>".
struct NavigationSource: PaletteSource {
    func items(in context: PaletteContext) -> [PaletteItem] {
        let model = context.model
        let sidebar = SidebarSelection.allCases.enumerated().map { index, item in
            PaletteItem(
                id: "sidebar.\(item.rawValue)", title: "Go to \(item.title)", symbol: item.symbol,
                shortcut: index < 9 ? "⌘\(index + 1)" : nil
            ) {
                model.selection = item
            }
        }
        let folders = model.accounts.flatMap { account in
            Self.folderPaths(FolderTree.build(model.foldersByAccount[account.id] ?? [])).map { node, path in
                PaletteItem(
                    id: "folder.\(node.id)",
                    title: "Go to \(([account.displayName] + path).joined(separator: " › "))",
                    symbol: node.symbol, keywords: [account.emailAddress]
                ) {
                    model.selection = .mailboxes
                    model.mailboxFolderID = node.id
                }
            }
        }
        return sidebar + folders
    }

    /// The selectable nodes of a folder tree in display order, with the titles leading to each.
    static func folderPaths(_ nodes: [FolderNode], parents: [String] = []) -> [(FolderNode, [String])] {
        nodes.flatMap { node in
            let path = parents + [node.title]
            let own: [(FolderNode, [String])] = node.isSelectable ? [(node, path)] : []
            return own + folderPaths(node.children ?? [], parents: path)
        }
    }
}

/// The calendar's Day, Week and Month views, and any day the typed text names
/// ("next friday", "dec 24").
struct CalendarSource: PaletteSource {
    func items(in context: PaletteContext) -> [PaletteItem] {
        let model = context.model
        return CalendarMode.allCases.enumerated().map { index, mode in
            PaletteItem(
                id: "calendar.\(mode.rawValue)", title: "\(mode.label) View", symbol: "calendar",
                shortcut: "⌥⌘\(index + 1)", keywords: ["Calendar \(mode.label)"]
            ) {
                model.selection = .calendar
                model.palette.request(.mode(mode))
            }
        }
    }

    func results(for query: String, in context: PaletteContext) async -> [PaletteItem] {
        guard let day = PaletteDateQuery.day(in: query) else { return [] }
        let model = context.model
        let title = day.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        return [
            PaletteItem(id: "calendar.day", title: "Go to \(title)", symbol: "calendar", recordsUse: false) {
                model.selection = .calendar
                model.palette.request(.day(day))
            },
        ]
    }
}

/// The top local search hits across all mail, under a "Messages" heading. Running one opens
/// its folder with the same search and selects the message.
struct MessagesSource: PaletteSource {
    static let section = "Messages"
    static let limit = 5

    func results(for query: String, in context: PaletteContext) async -> [PaletteItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2 else { return [] }
        let model = context.model
        var hits: [MessageSummary] = []
        for await found in model.library.search(SearchQuery(text, scope: .allMail), limit: Self.limit) {
            hits = found
            break
        }
        return hits.map { message in
            let sender = message.from.first.map { $0.name ?? $0.address } ?? ""
            let subject = message.subject.isEmpty ? "No Subject" : message.subject
            return PaletteItem(
                id: "message.\(message.id)",
                title: sender.isEmpty ? subject : "\(subject) · \(sender)",
                symbol: "envelope", section: Self.section, recordsUse: false
            ) {
                let folderID = "\(message.accountID.uuidString)|\(message.folderPath)"
                model.pendingMessage = AppModel.PendingMessage(folderID: folderID, query: text, messageID: message.id)
                model.selection = .mailboxes
                model.mailboxFolderID = folderID
            }
        }
    }
}
