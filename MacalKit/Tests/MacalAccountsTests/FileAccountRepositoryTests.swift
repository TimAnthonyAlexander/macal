import Foundation
import MacalCore
import Testing
@testable import MacalAccounts

@Suite struct FileAccountRepositoryTests {
    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "MacalAccountsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func account(_ name: String) -> MailAccount {
        MailAccount(
            displayName: name,
            emailAddress: "\(name.lowercased())@example.com",
            username: "\(name.lowercased())@example.com",
            auth: .password,
            imap: ServerEndpoint(host: "imap.example.com", port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.example.com", port: 587, security: .startTLS),
            internetAccountsIdentifier: name == "Alpha" ? "IA-1" : nil)
    }

    @Test func emptyWhenNoFileExists() throws {
        try withTemporaryDirectory { directory throws in
            let repository = FileAccountRepository(directory: directory.appending(path: "nested"))
            #expect(try repository.allAccounts().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)))
        }
    }

    @Test func savesInInsertionOrderAndRoundTrips() throws {
        try withTemporaryDirectory { directory throws in
            let repository = FileAccountRepository(directory: directory.appending(path: "nested"))
            let charlie = account("Charlie")
            let alpha = account("Alpha")
            let bravo = account("Bravo")
            try repository.save(charlie)
            try repository.save(alpha)
            try repository.save(bravo)

            #expect(try repository.allAccounts() == [charlie, alpha, bravo])
            // A second instance on the same directory reads the same data.
            #expect(try FileAccountRepository(directory: directory.appending(path: "nested")).allAccounts()
                == [charlie, alpha, bravo])

            let json = try String(contentsOf: repository.fileURL, encoding: .utf8)
            #expect(json.contains("\n  "))
            #expect(json.contains("\"internetAccountsIdentifier\" : \"IA-1\""))
        }
    }

    @Test func updateReplacesInPlace() throws {
        try withTemporaryDirectory { directory throws in
            let repository = FileAccountRepository(directory: directory)
            let first = account("First")
            var second = account("Second")
            let third = account("Third")
            for item in [first, second, third] { try repository.save(item) }

            second.displayName = "Second Renamed"
            second.smtp = ServerEndpoint(host: "smtp2.example.com", port: 465, security: .tls)
            try repository.save(second)

            #expect(try repository.allAccounts() == [first, second, third])
        }
    }

    @Test func deleteRemovesOnlyThatAccount() throws {
        try withTemporaryDirectory { directory throws in
            let repository = FileAccountRepository(directory: directory)
            let first = account("First")
            let second = account("Second")
            try repository.save(first)
            try repository.save(second)

            try repository.delete(id: first.id)
            try repository.delete(id: UUID())

            #expect(try repository.allAccounts() == [second])
        }
    }

    @Test func concurrentSavesKeepEveryAccount() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "MacalAccountsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = FileAccountRepository(directory: directory)

        let accounts = (0..<40).map { account("Account\($0)") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for item in accounts {
                group.addTask { try repository.save(item) }
            }
            try await group.waitForAll()
        }

        #expect(Set(try repository.allAccounts()) == Set(accounts))
    }
}
