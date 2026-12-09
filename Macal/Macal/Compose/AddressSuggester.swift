import Contacts
import Foundation
import MacalKit

/// Recipient suggestions: the user's contacts merged with addresses seen in cached mail.
///
/// Contacts access is asked for the first time the user types in a recipient field, never
/// at launch. Without access, only mail addresses are suggested.
@MainActor
final class AddressSuggester {
    static let shared = AddressSuggester()

    struct Entry: Sendable, Hashable {
        let name: String?
        let address: String
    }

    private var contacts: [Entry]?
    private var loadTask: Task<[Entry], Never>?
    private var didAskForAccess = false
    private var changeObserver: NSObjectProtocol?

    private init() {
        changeObserver = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.contacts = nil
                self?.loadTask = nil
            }
        }
    }

    /// Call when the user starts typing in a recipient field.
    func userStartedTyping() {
        guard !didAskForAccess else { return }
        didAskForAccess = true
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else { return }
        Task {
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        }
    }

    /// Up to `limit` suggestions for `query`, without the addresses in `excluding`.
    func suggestions(for query: String, library: any MailLibrary, excluding: Set<String>, limit: Int = 8) async -> [EmailAddress] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        async let mail = library.addressSuggestions(matching: needle, limit: limit * 2)
        let contactMatches = await contactEntries().filter { Self.matches($0, needle) }
        let mailMatches = await mail

        var seen = excluding
        var merged: [(entry: Entry, rank: Int, order: Int)] = []
        var namesByAddress: [String: String] = [:]
        for entry in contactMatches {
            if let name = entry.name { namesByAddress[entry.address.lowercased()] = name }
        }
        func add(_ entry: Entry) {
            let key = entry.address.lowercased()
            guard seen.insert(key).inserted else { return }
            let name = entry.name?.isEmpty == false ? entry.name : namesByAddress[key]
            let named = Entry(name: name, address: entry.address)
            merged.append((named, Self.rank(named, needle), merged.count))
        }
        // Mail addresses come ranked by use; contacts fill in names and the rest.
        for address in mailMatches { add(Entry(name: address.name, address: address.address)) }
        for entry in contactMatches { add(entry) }

        return merged
            .sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
            .prefix(limit)
            .map { EmailAddress(name: $0.entry.name, address: $0.entry.address) }
    }

    /// 0 when a word of the name or the address starts with the query, 1 otherwise.
    private static func rank(_ entry: Entry, _ needle: String) -> Int {
        let lowered = needle.lowercased()
        let words = ((entry.name ?? "") + " " + entry.address)
            .lowercased()
            .split { $0 == " " || $0 == "." || $0 == "@" || $0 == "-" || $0 == "_" }
        return words.contains { $0.hasPrefix(lowered) } ? 0 : 1
    }

    private static func matches(_ entry: Entry, _ needle: String) -> Bool {
        entry.address.localizedCaseInsensitiveContains(needle)
            || (entry.name?.localizedCaseInsensitiveContains(needle) ?? false)
    }

    // MARK: Contacts

    private func contactEntries() async -> [Entry] {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return [] }
        if let contacts { return contacts }
        let task = loadTask ?? Task.detached(priority: .userInitiated) { Self.loadContacts() }
        loadTask = task
        let entries = await task.value
        contacts = entries
        return entries
    }

    /// Every email address of every contact, with the contact's full name.
    private nonisolated static func loadContacts() -> [Entry] {
        let store = CNContactStore()
        let keys: [any CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true
        var entries: [Entry] = []
        try? store.enumerateContacts(with: request) { contact, _ in
            guard !contact.emailAddresses.isEmpty else { return }
            var name = CNContactFormatter.string(from: contact, style: .fullName)
            if name?.isEmpty ?? true, !contact.organizationName.isEmpty { name = contact.organizationName }
            for email in contact.emailAddresses {
                let address = (email.value as String).trimmingCharacters(in: .whitespaces)
                if !address.isEmpty { entries.append(Entry(name: name, address: address)) }
            }
        }
        return entries
    }
}
