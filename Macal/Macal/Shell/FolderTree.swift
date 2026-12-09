import Foundation
import MacalKit

/// One row of an account's folder tree in the Mailboxes pane.
struct FolderNode: Identifiable, Hashable {
    /// `MailFolder.id`, or `accountID|path` for a parent the server did not list.
    let id: String
    let title: String
    let symbol: String
    /// Nil for a parent the server did not list.
    let folder: MailFolder?
    var children: [FolderNode]?

    var isSelectable: Bool { folder?.isSelectable ?? false }
}

/// Builds the folder tree from the flat folder list: paths are split on each folder's
/// delimiter, and the standard role folders are pulled to the top in a fixed order,
/// wherever they live in the hierarchy (Gmail keeps them under "[Gmail]").
nonisolated enum FolderTree {
    static let pinnedRoles: [FolderRole] = [.inbox, .drafts, .sent, .archive, .junk, .trash]

    static func build(_ folders: [MailFolder]) -> [FolderNode] {
        guard let accountID = folders.first?.accountID else { return [] }

        var byPath: [String: MailFolder] = [:]
        for folder in folders { byPath[folder.path] = folder }

        // parent path -> child paths; "" is the root. Missing parents are added as virtual nodes.
        var childPaths: [String: [String]] = [:]
        var virtualNames: [String: String] = [:]
        var known = Set<String>()

        func register(_ path: String, delimiter: String?) {
            guard known.insert(path).inserted else { return }
            let parts = components(of: path, delimiter: delimiter)
            guard parts.count > 1, let delimiter else {
                childPaths["", default: []].append(path)
                return
            }
            let parent = parts.dropLast().joined(separator: delimiter)
            if byPath[parent] == nil, virtualNames[parent] == nil {
                virtualNames[parent] = ModifiedUTF7.decode(parts[parts.count - 2])
            }
            register(parent, delimiter: delimiter)
            childPaths[parent, default: []].append(path)
        }
        for folder in folders { register(folder.path, delimiter: folder.delimiter) }

        let pinned: [(FolderRole, MailFolder)] = pinnedRoles.compactMap { role in
            folders.first { $0.role == role }.map { (role, $0) }
        }
        let pinnedPaths = Set(pinned.map(\.1.path))

        func node(for path: String) -> FolderNode? {
            let children = (childPaths[path] ?? [])
                .filter { !pinnedPaths.contains($0) }
                .compactMap(node(for:))
                .sorted(by: ordered)
            if let folder = byPath[path] {
                // Containers that can't be opened and hold nothing are noise.
                if !folder.isSelectable && children.isEmpty { return nil }
                return FolderNode(
                    id: folder.id, title: title(for: folder), symbol: symbol(for: folder.role),
                    folder: folder, children: children.isEmpty ? nil : children)
            }
            guard !children.isEmpty else { return nil }
            return FolderNode(
                id: "\(accountID.uuidString)|\(path)", title: virtualNames[path] ?? path, symbol: "folder",
                folder: nil, children: children)
        }

        let top = pinned.compactMap { node(for: $0.1.path) }
        let rest = (childPaths[""] ?? [])
            .filter { !pinnedPaths.contains($0) }
            .compactMap(node(for:))
            .sorted(by: ordered)
        return top + rest
    }

    static func symbol(for role: FolderRole) -> String {
        switch role {
        case .inbox: "tray"
        case .sent: "paperplane"
        case .drafts: "doc"
        case .trash: "trash"
        case .junk: "xmark.bin"
        case .archive: "archivebox"
        case .all: "tray.full"
        case .flagged: "flag"
        case .important: "exclamationmark.circle"
        case .none: "folder"
        }
    }

    /// Standard names for the pinned roles (each role belongs to at most one folder);
    /// the server's own name for everything else.
    static func title(for folder: MailFolder) -> String {
        switch folder.role {
        case .inbox: "Inbox"
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .archive: "Archive"
        case .junk: "Junk"
        case .trash: "Trash"
        case .all, .flagged, .important, .none: folder.displayName
        }
    }

    private static func components(of path: String, delimiter: String?) -> [String] {
        guard let delimiter, !delimiter.isEmpty else { return [path] }
        let parts = path.components(separatedBy: delimiter).filter { !$0.isEmpty }
        return parts.isEmpty ? [path] : parts
    }

    private static func ordered(_ lhs: FolderNode, _ rhs: FolderNode) -> Bool {
        lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }
}
