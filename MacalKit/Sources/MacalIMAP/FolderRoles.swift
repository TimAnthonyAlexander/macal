import Foundation
import MacalCore

/// One LIST entry, reduced to what role detection needs.
public struct FolderCandidate: Sendable, Hashable {
    /// Raw mailbox name as the server sent it (modified UTF-7).
    public var path: String
    public var delimiter: String?
    /// Mailbox attributes as sent, e.g. `\Sent`, `\HasNoChildren`.
    public var attributes: [String]

    public init(path: String, delimiter: String?, attributes: [String]) {
        self.path = path
        self.delimiter = delimiter
        self.attributes = attributes
    }

    public var isSelectable: Bool {
        !attributes.contains { ["\\noselect", "\\nonexistent"].contains($0.lowercased()) }
    }

    public var isInbox: Bool { path.caseInsensitiveCompare("INBOX") == .orderedSame }

    /// Raw path components, split on the delimiter.
    var components: [String] {
        guard let delimiter, !delimiter.isEmpty else { return [path] }
        let parts = path.components(separatedBy: delimiter).filter { !$0.isEmpty }
        return parts.isEmpty ? [path] : parts
    }

    /// The last path component decoded from modified UTF-7. INBOX shows as "Inbox".
    public var displayName: String {
        if isInbox { return "Inbox" }
        return ModifiedUTF7.decode(components.last ?? path)
    }
}

/// Assigns each folder a `FolderRole`: INBOX by name, then SPECIAL-USE (RFC 6154) and Gmail
/// XLIST attributes, then well-known names for roles nothing claimed. Every role except `.none`
/// goes to at most one folder.
public enum FolderRoleResolver {
    /// Roles in the order they are returned, one per candidate.
    public static func resolve(_ candidates: [FolderCandidate]) -> [FolderRole] {
        var roles = Array(repeating: FolderRole.none, count: candidates.count)
        var claimed = Set<FolderRole>()

        if let inbox = candidates.firstIndex(where: \.isInbox) {
            roles[inbox] = .inbox
            claimed.insert(.inbox)
        }

        // SPECIAL-USE / XLIST attributes.
        let marked = candidates.indices.compactMap { index -> (index: Int, role: FolderRole)? in
            guard roles[index] == .none, let role = specialUseRole(candidates[index].attributes) else { return nil }
            return (index, role)
        }
        for role in FolderRole.allCases where !claimed.contains(role) {
            let contenders = marked.filter { $0.role == role }.map(\.index)
            guard let winner = best(of: contenders, in: candidates, for: role) else { continue }
            roles[winner] = role
            claimed.insert(role)
        }

        // Well-known names, only for unmarked, selectable, shallow folders.
        let unmarked = candidates.indices.filter { index in
            roles[index] == .none
                && specialUseRole(candidates[index].attributes) == nil
                && candidates[index].isSelectable
                && isShallow(candidates[index])
        }
        for role in nameFallbackRoles where !claimed.contains(role) {
            let contenders = unmarked.filter { roles[$0] == .none && nameRank(candidates[$0], role) != nil }
            guard let winner = best(of: contenders, in: candidates, for: role) else { continue }
            roles[winner] = role
            claimed.insert(role)
        }
        return roles
    }

    // MARK: - Attributes

    static func specialUseRole(_ attributes: [String]) -> FolderRole? {
        let lowered = Set(attributes.map { $0.lowercased() })
        let mapping: [(String, FolderRole)] = [
            ("\\sent", .sent), ("\\drafts", .drafts), ("\\trash", .trash),
            ("\\junk", .junk), ("\\spam", .junk),
            ("\\archive", .archive), ("\\all", .all), ("\\allmail", .all),
            ("\\flagged", .flagged), ("\\starred", .flagged), ("\\important", .important),
        ]
        return mapping.first { lowered.contains($0.0) }?.1
    }

    // MARK: - Names

    static let nameFallbackRoles: [FolderRole] = [.sent, .drafts, .trash, .junk, .archive]

    /// Well-known names per role, most conventional first. Compared case-insensitively
    /// against the decoded last path component.
    static let wellKnownNames: [FolderRole: [String]] = [
        .sent: [
            "sent", "sent messages", "sent items", "sent mail", "gesendet", "gesendete objekte",
            "gesendete elemente", "gesendete nachrichten", "envoyés", "messages envoyés", "enviados",
            "elementos enviados", "inviati", "posta inviata", "verzonden", "verzonden items", "skickat",
            "wysłane",
        ],
        .drafts: [
            "drafts", "draft", "entwürfe", "entwurf", "brouillons", "borradores", "bozze", "concepten",
            "utkast", "kopie robocze",
        ],
        .trash: [
            "trash", "deleted", "deleted messages", "deleted items", "bin", "papierkorb",
            "gelöschte elemente", "gelöschte objekte", "gelöschte nachrichten", "corbeille", "papelera",
            "cestino", "prullenbak", "papperskorgen", "kosz",
        ],
        .junk: [
            "junk", "spam", "spambox", "junk-e-mail", "junk e-mail", "junk email", "junk mail",
            "bulk mail", "courrier indésirable", "correo no deseado", "posta indesiderata",
            "ongewenste e-mail", "skräppost",
        ],
        .archive: ["archive", "archiv", "archives", "archivo", "archivio", "archief", "arkiv"],
    ]

    static func nameRank(_ candidate: FolderCandidate, _ role: FolderRole) -> Int? {
        let name = candidate.displayName.lowercased().trimmingCharacters(in: .whitespaces)
        return wellKnownNames[role]?.firstIndex(of: name)
    }

    /// Top-level folders and direct children of INBOX (`INBOX.Sent` on Courier-style servers).
    static func isShallow(_ candidate: FolderCandidate) -> Bool {
        let components = candidate.components
        if components.count == 1 { return true }
        return components.count == 2 && components[0].caseInsensitiveCompare("INBOX") == .orderedSame
    }

    /// Picks the winner among folders competing for one role: selectable first, then the most
    /// conventional name, then the shallowest path, then server order.
    private static func best(of indices: [Int], in candidates: [FolderCandidate], for role: FolderRole) -> Int? {
        func rank(_ index: Int) -> [Int] {
            let candidate = candidates[index]
            return [
                candidate.isSelectable ? 0 : 1,
                nameRank(candidate, role) ?? Int.max,
                candidate.components.count,
                index,
            ]
        }
        return indices.min { rank($0).lexicographicallyPrecedes(rank($1)) }
    }
}
