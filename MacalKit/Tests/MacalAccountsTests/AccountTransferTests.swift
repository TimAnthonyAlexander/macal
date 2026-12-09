import Foundation
import MacalCore
import Testing
@testable import MacalAccounts

@Suite struct AccountTransferTests {
    private let passphrase = "correct horse battery"

    private func account(_ name: String, host: String = "imap.example.com", id: UUID = UUID()) -> MailAccount {
        MailAccount(
            id: id,
            displayName: name,
            emailAddress: "\(name.lowercased())@example.com",
            username: "\(name.lowercased())@example.com",
            auth: .password,
            imap: ServerEndpoint(host: host, port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.example.com", port: 587, security: .startTLS),
            senderName: "\(name) Example",
            signature: "-- \n\(name)")
    }

    private let sample = Self.makeSample()

    private static func makeSample() -> [TransferredAccount] {
        func account(_ name: String, host: String = "imap.example.com") -> MailAccount {
            MailAccount(
                displayName: name, emailAddress: "\(name.lowercased())@example.com",
                username: "\(name.lowercased())@example.com", auth: .password,
                imap: ServerEndpoint(host: host, port: 993, security: .tls),
                smtp: ServerEndpoint(host: "smtp.example.com", port: 587, security: .startTLS),
                senderName: "\(name) Example", signature: "-- \n\(name)")
        }
        var microsoft = account("Work", host: "outlook.office365.com")
        microsoft.auth = .microsoftOAuth
        return [
            TransferredAccount(account: account("Home"), credential: .password("fake-password-1")),
            TransferredAccount(
                account: microsoft,
                credential: .oauth(OAuthTokens(
                    accessToken: "fake-access", refreshToken: "fake-refresh",
                    expiresAt: Date(timeIntervalSinceReferenceDate: 800_000_000))),
                sendsThroughMicrosoftGraph: true),
        ]
    }

    /// The envelope as a JSON dictionary, changed by `change`, encoded again.
    private func edited(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        let parsed = try JSONSerialization.jsonObject(with: data)
        var object = try #require(parsed as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func editedKDF(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        try edited(data) { object in
            var kdf = object["kdf"] as? [String: Any] ?? [:]
            change(&kdf)
            object["kdf"] = kdf
        }
    }

    private func expectError(_ expected: AccountTransferError, _ body: () throws -> Void) {
        #expect(throws: expected) { try body() }
    }

    // MARK: Envelope

    @Test func roundTripKeepsAccountsCredentialsAndTransport() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        let file = try AccountTransferFile.open(data)
        #expect(try file.accounts(passphrase: passphrase) == sample)
    }

    @Test func envelopeHasTheDocumentedShape() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        let parsed = try JSONSerialization.jsonObject(with: data)
        let object = try #require(parsed as? [String: Any])
        #expect(Set(object.keys) == ["format", "version", "kdf", "sealed"])
        #expect(object["format"] as? String == "macal-accounts")
        #expect(object["version"] as? Int == 1)
        let kdf = try #require(object["kdf"] as? [String: Any])
        #expect(kdf["name"] as? String == "PBKDF2-SHA256")
        #expect(try #require(kdf["iterations"] as? Int) >= 600_000)
        let saltText = try #require(kdf["salt"] as? String)
        let salt = try #require(Data(base64Encoded: saltText))
        #expect(salt.count >= 16)
        let sealedText = try #require(object["sealed"] as? String)
        #expect(Data(base64Encoded: sealedText) != nil)
        // No secret or account detail is readable outside the sealed data.
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["fake-password-1", "fake-access", "fake-refresh", "home@example.com"] {
            #expect(!text.contains(secret))
        }
    }

    @Test func eachExportUsesItsOwnSalt() throws {
        let first = try AccountTransferFile.open(try AccountTransferFile.seal(sample, passphrase: passphrase))
        let second = try AccountTransferFile.open(try AccountTransferFile.seal(sample, passphrase: passphrase))
        #expect(first.salt != second.salt)
        #expect(first.sealed != second.sealed)
    }

    @Test func payloadHoldsBothCredentialKinds() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        let accounts = try AccountTransferFile.open(data).accounts(passphrase: passphrase)
        #expect(accounts.count == 2)
        #expect(accounts[0].credential == .password("fake-password-1"))
        guard case .oauth(let tokens) = accounts[1].credential else {
            Issue.record("Expected OAuth tokens")
            return
        }
        #expect(tokens.accessToken == "fake-access")
        #expect(tokens.refreshToken == "fake-refresh")
        #expect(tokens.expiresAt == Date(timeIntervalSinceReferenceDate: 800_000_000))
        #expect(accounts[1].sendsThroughMicrosoftGraph)
        #expect(!accounts[0].sendsThroughMicrosoftGraph)
    }

    @Test func passphraseIsNormalized() throws {
        // "é" precomposed on export, decomposed on import.
        let data = try AccountTransferFile.seal(sample, passphrase: "caf\u{E9} au lait")
        #expect(try AccountTransferFile.open(data).accounts(passphrase: "cafe\u{301} au lait") == sample)
    }

    @Test func wrongPassphrase() throws {
        let file = try AccountTransferFile.open(try AccountTransferFile.seal(sample, passphrase: passphrase))
        expectError(.wrongPassphrase) { _ = try file.accounts(passphrase: "incorrect horse") }
        expectError(.wrongPassphrase) { _ = try file.accounts(passphrase: "") }
    }

    @Test func tamperedCiphertext() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        let tampered = try edited(data) { object in
            var bytes = [UInt8](Data(base64Encoded: object["sealed"] as! String)!)
            bytes[bytes.count / 2] ^= 0x01
            object["sealed"] = Data(bytes).base64EncodedString()
        }
        let file = try AccountTransferFile.open(tampered)
        expectError(.wrongPassphrase) { _ = try file.accounts(passphrase: passphrase) }
    }

    @Test func truncatedOrUnreadableSealedDataIsDamaged() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        expectError(.damaged) {
            _ = try AccountTransferFile.open(try edited(data) { $0["sealed"] = Data(count: 10).base64EncodedString() })
        }
        expectError(.damaged) { _ = try AccountTransferFile.open(try edited(data) { $0["sealed"] = "not base64 !" }) }
        expectError(.damaged) { _ = try AccountTransferFile.open(try edited(data) { $0["sealed"] = nil }) }
    }

    @Test func tamperedEnvelopeFields() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)

        // Changed but plausible values no longer authenticate.
        let moreIterations = try editedKDF(data) { $0["iterations"] = 600_001 }
        expectError(.wrongPassphrase) { _ = try AccountTransferFile.open(moreIterations).accounts(passphrase: passphrase) }
        let otherSalt = try editedKDF(data) { $0["salt"] = Data(repeating: 7, count: 16).base64EncodedString() }
        expectError(.wrongPassphrase) { _ = try AccountTransferFile.open(otherSalt).accounts(passphrase: passphrase) }

        // Out-of-range or missing values are refused before decrypting.
        expectError(.damaged) { _ = try AccountTransferFile.open(try editedKDF(data) { $0["iterations"] = 1_000 }) }
        expectError(.damaged) { _ = try AccountTransferFile.open(try editedKDF(data) { $0["iterations"] = 1_000_000_000 }) }
        expectError(.damaged) {
            _ = try AccountTransferFile.open(try editedKDF(data) { $0["salt"] = Data(count: 8).base64EncodedString() })
        }
        expectError(.damaged) { _ = try AccountTransferFile.open(try editedKDF(data) { $0["name"] = "scrypt" }) }
        expectError(.damaged) { _ = try AccountTransferFile.open(try edited(data) { $0["kdf"] = nil }) }
        expectError(.damaged) { _ = try AccountTransferFile.open(try edited(data) { $0["version"] = 0 }) }
        expectError(.damaged) { _ = try AccountTransferFile.open(try edited(data) { $0["version"] = nil }) }
    }

    @Test func unknownFormat() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        expectError(.unknownFormat) { _ = try AccountTransferFile.open(try edited(data) { $0["format"] = "other" }) }
        expectError(.unknownFormat) { _ = try AccountTransferFile.open(try edited(data) { $0["format"] = nil }) }
        expectError(.unknownFormat) { _ = try AccountTransferFile.open(Data("hello".utf8)) }
        expectError(.unknownFormat) { _ = try AccountTransferFile.open(Data("[1, 2]".utf8)) }
    }

    @Test func versionTooNew() throws {
        let data = try AccountTransferFile.seal(sample, passphrase: passphrase)
        expectError(.newerVersion(2)) { _ = try AccountTransferFile.open(try edited(data) { $0["version"] = 2 }) }
    }

    // MARK: Passphrase rules

    @Test func passphraseRules() {
        #expect(AccountTransfer.passphraseProblem("", confirmation: "") == .tooShort)
        #expect(AccountTransfer.passphraseProblem("1234567", confirmation: "1234567") == .tooShort)
        #expect(AccountTransfer.passphraseProblem("12345678", confirmation: "12345679") == .mismatch)
        #expect(AccountTransfer.passphraseProblem("12345678", confirmation: "12345678") == nil)
    }

    // MARK: Import planning

    @Test func duplicatesAreDetectedByAddressAndIMAPHost() {
        let existing = [account("Home")]
        var sameUpper = account("Home")
        sameUpper.emailAddress = "HOME@Example.com"
        sameUpper.imap.host = "IMAP.example.com"
        #expect(AccountTransfer.isAlreadyPresent(sameUpper, in: existing))
        #expect(!AccountTransfer.isAlreadyPresent(account("Home", host: "imap.other.com"), in: existing))
        #expect(!AccountTransfer.isAlreadyPresent(account("Work"), in: existing))
    }

    @Test func accountsToAddDropsDuplicatesAndRenumbersCollidingIDs() {
        let sharedID = UUID()
        let existing = [account("Home", id: sharedID)]
        let duplicate = TransferredAccount(account: account("Home"), credential: .password("fake-1"))
        let colliding = TransferredAccount(account: account("Work", id: sharedID), credential: .password("fake-2"))
        let fresh = TransferredAccount(account: account("Other"), credential: .password("fake-3"))
        // Same ID twice in the file, different accounts.
        let collidingInFile = TransferredAccount(account: account("Spare", id: fresh.id), credential: .password("fake-4"))
        let replacement = UUID()
        var issued: [UUID] = [sharedID, replacement, UUID()]

        let result = AccountTransfer.accountsToAdd(
            [duplicate, colliding, fresh, collidingInFile], existing: existing,
            makeID: { issued.removeFirst() })

        #expect(result.map(\.account.displayName) == ["Work", "Other", "Spare"])
        // The first issued ID was taken too, so the next one was used.
        #expect(result[0].account.id == replacement)
        #expect(result[0].credential == .password("fake-2"))
        #expect(result[1].account.id == fresh.id)
        #expect(result[2].account.id != fresh.id)
        #expect(Set(result.map(\.account.id)).count == 3)
        #expect(!result.map(\.account.id).contains(sharedID))
    }

    @Test func accountsToAddDropsDuplicatesWithinTheFile() {
        let first = TransferredAccount(account: account("Home"), credential: .password("fake-1"))
        let second = TransferredAccount(account: account("Home"), credential: .password("fake-2"))
        let result = AccountTransfer.accountsToAdd([first, second], existing: [])
        #expect(result == [first])
    }

    // MARK: Files

    @Test func writtenFileReadsBack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "MacalAccountTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Macal Accounts.\(AccountTransferFile.fileExtension)")
        try AccountTransferFile.seal(sample, passphrase: passphrase).write(to: url, options: .atomic)
        let file = try AccountTransferFile.open(try Data(contentsOf: url))
        #expect(try file.accounts(passphrase: passphrase) == sample)
    }
}
