import Foundation
import MacalCore
import Synchronization

/// Stores the account list as pretty-printed JSON at `<directory>/accounts.json`.
/// Accounts keep their insertion order; saving an existing account replaces it in place.
/// Every call reads the file, so several instances on the same directory stay consistent.
public final class FileAccountRepository: AccountRepository {
    public let fileURL: URL
    private let lock = Mutex(())

    /// `~/Library/Application Support/Macal/`.
    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Macal", directoryHint: .isDirectory)
    }

    /// - Parameter directory: Where `accounts.json` lives. Created on the first save.
    public init(directory: URL = FileAccountRepository.defaultDirectory) {
        self.fileURL = directory.appending(path: "accounts.json", directoryHint: .notDirectory)
    }

    public func allAccounts() throws -> [MailAccount] {
        try lock.withLock { _ in try load() }
    }

    public func save(_ account: MailAccount) throws {
        try lock.withLock { _ in
            var accounts = try load()
            if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[index] = account
            } else {
                accounts.append(account)
            }
            try store(accounts)
        }
    }

    public func delete(id: UUID) throws {
        try lock.withLock { _ in
            var accounts = try load()
            let countBefore = accounts.count
            accounts.removeAll { $0.id == id }
            if accounts.count != countBefore {
                try store(accounts)
            }
        }
    }

    private func load() throws -> [MailAccount] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return try JSONDecoder().decode([MailAccount].self, from: data)
    }

    private func store(_ accounts: [MailAccount]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(accounts).write(to: fileURL, options: .atomic)
    }
}
