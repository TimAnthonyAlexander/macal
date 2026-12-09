import CommonCrypto
import CryptoKit
import Foundation
import MacalCore

/// One account in an export file: the `MailAccount` as `accounts.json` stores it, its
/// credential, and whether a Microsoft account sends through Microsoft Graph.
public struct TransferredAccount: Codable, Sendable, Hashable, Identifiable {
    public var account: MailAccount
    public var credential: Credential
    public var sendsThroughMicrosoftGraph: Bool

    public var id: UUID { account.id }

    public init(account: MailAccount, credential: Credential, sendsThroughMicrosoftGraph: Bool = false) {
        self.account = account
        self.credential = credential
        self.sendsThroughMicrosoftGraph = sendsThroughMicrosoftGraph
    }
}

public enum AccountTransferError: Error, Sendable, Hashable, LocalizedError {
    /// Not JSON, or `format` is not "macal-accounts".
    case unknownFormat
    /// Written by a newer Macal.
    case newerVersion(Int)
    /// The envelope's fields are missing or out of range, or the decrypted payload is unreadable.
    case damaged
    /// AES-GCM refused the data: the passphrase is wrong, or the sealed data or the envelope
    /// fields bound to it were changed. AES-GCM cannot tell these apart.
    case wrongPassphrase
    /// CommonCrypto failed to derive the key.
    case keyDerivationFailed

    public var errorDescription: String? {
        switch self {
        case .unknownFormat:
            "This isn’t a Macal accounts file."
        case .newerVersion:
            "This file was exported by a newer version of Macal. Update Macal to import it."
        case .damaged:
            "This file is damaged and can’t be read."
        case .wrongPassphrase:
            "The passphrase is wrong, or the file was changed after it was exported."
        case .keyDerivationFailed:
            "Macal couldn’t derive a key from the passphrase."
        }
    }
}

/// A `.macalaccounts` file: a JSON envelope
/// `{format: "macal-accounts", version: 1, kdf: {name: "PBKDF2-SHA256", iterations, salt}, sealed}`.
/// `sealed` is AES-GCM (nonce, ciphertext and tag, base64) over the JSON payload
/// `{accounts: [TransferredAccount]}`, with the key from PBKDF2-SHA256 over the passphrase.
/// The envelope's header fields are bound to the ciphertext as authenticated data.
public struct AccountTransferFile: Sendable, Hashable {
    public static let format = "macal-accounts"
    public static let currentVersion = 1
    public static let fileExtension = "macalaccounts"
    public static let kdfName = "PBKDF2-SHA256"
    public static let iterations = 600_000
    public static let saltLength = 16
    /// Files claiming more are refused as damaged, so a changed file can't stall the import.
    static let maximumIterations = 10_000_000
    /// 12-byte nonce plus 16-byte tag.
    static let minimumSealedLength = 28

    public let version: Int
    public let iterations: Int
    public let salt: Data
    public let sealed: Data

    // MARK: Writing

    /// Encrypts `accounts` under `passphrase` and returns the file's bytes.
    public static func seal(_ accounts: [TransferredAccount], passphrase: String) throws -> Data {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let header = Header(version: currentVersion, iterations: iterations, salt: salt)
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let payload = try JSONEncoder().encode(Payload(accounts: accounts))
        guard let combined = try AES.GCM.seal(payload, using: key, authenticating: header.authenticatedData).combined
        else { throw AccountTransferError.damaged }
        let envelope = Envelope(
            format: format, version: currentVersion,
            kdf: Envelope.KDF(name: kdfName, iterations: iterations, salt: salt.base64EncodedString()),
            sealed: combined.base64EncodedString())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(envelope)
    }

    // MARK: Reading

    /// Reads the envelope without the passphrase. Throws `unknownFormat`, `newerVersion` or `damaged`.
    public static func open(_ data: Data) throws -> AccountTransferFile {
        guard let probe = try? JSONDecoder().decode(Probe.self, from: data), probe.format == format else {
            throw AccountTransferError.unknownFormat
        }
        guard let version = probe.version, version >= 1 else { throw AccountTransferError.damaged }
        guard version <= currentVersion else { throw AccountTransferError.newerVersion(version) }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.kdf.name == kdfName,
              (iterations...maximumIterations).contains(envelope.kdf.iterations),
              let salt = Data(base64Encoded: envelope.kdf.salt), salt.count >= saltLength,
              let sealed = Data(base64Encoded: envelope.sealed), sealed.count >= minimumSealedLength
        else { throw AccountTransferError.damaged }
        return AccountTransferFile(version: version, iterations: envelope.kdf.iterations, salt: salt, sealed: sealed)
    }

    /// Decrypts the accounts. Throws `wrongPassphrase` or `damaged`.
    public func accounts(passphrase: String) throws -> [TransferredAccount] {
        guard !passphrase.isEmpty else { throw AccountTransferError.wrongPassphrase }
        let key = try Self.deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let header = Header(version: version, iterations: iterations, salt: salt)
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(combined: sealed)
        } catch {
            throw AccountTransferError.damaged
        }
        let payload: Data
        do {
            payload = try AES.GCM.open(box, using: key, authenticating: header.authenticatedData)
        } catch {
            throw AccountTransferError.wrongPassphrase
        }
        do {
            return try JSONDecoder().decode(Payload.self, from: payload).accounts
        } catch {
            throw AccountTransferError.damaged
        }
    }

    // MARK: Key

    /// PBKDF2-SHA256 to a 256-bit key. The passphrase is NFC-normalized UTF-8, so the same
    /// passphrase typed on another Mac gives the same key.
    static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8).map { CChar(bitPattern: $0) }
        let saltBytes = [UInt8](salt)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &derived, derived.count)
        guard status == Int32(kCCSuccess) else { throw AccountTransferError.keyDerivationFailed }
        defer { for index in derived.indices { derived[index] = 0 } }
        return SymmetricKey(data: derived)
    }

    // MARK: Coding

    private struct Probe: Decodable {
        var format: String?
        var version: Int?
    }

    struct Envelope: Codable {
        var format: String
        var version: Int
        var kdf: KDF
        var sealed: String

        struct KDF: Codable {
            var name: String
            var iterations: Int
            var salt: String
        }
    }

    private struct Payload: Codable {
        var accounts: [TransferredAccount]
    }

    /// The envelope fields bound to the ciphertext, so changing any of them fails decryption.
    private struct Header {
        var version: Int
        var iterations: Int
        var salt: Data

        var authenticatedData: Data {
            Data("\(AccountTransferFile.format)|\(version)|\(AccountTransferFile.kdfName)|\(iterations)|\(salt.base64EncodedString())".utf8)
        }
    }
}

/// The rules around export and import that don't touch the Keychain or the file system.
public enum AccountTransfer {
    public static let minimumPassphraseLength = 8

    public enum PassphraseProblem: Sendable, Hashable {
        case tooShort
        case mismatch
    }

    /// The first problem with a new passphrase and its confirmation, or nil.
    public static func passphraseProblem(_ passphrase: String, confirmation: String) -> PassphraseProblem? {
        if passphrase.count < minimumPassphraseLength { return .tooShort }
        if passphrase != confirmation { return .mismatch }
        return nil
    }

    /// Same address and IMAP host as an account already in Macal (case-insensitive).
    public static func isAlreadyPresent(_ account: MailAccount, in existing: [MailAccount]) -> Bool {
        existing.contains {
            $0.emailAddress.caseInsensitiveCompare(account.emailAddress) == .orderedSame
                && $0.imap.host.caseInsensitiveCompare(account.imap.host) == .orderedSame
        }
    }

    /// The accounts to add: those already present are dropped, and an account whose ID is
    /// taken (by an existing account or one earlier in the list) gets a new ID from `makeID`.
    public static func accountsToAdd(
        _ selected: [TransferredAccount], existing: [MailAccount], makeID: () -> UUID = UUID.init
    ) -> [TransferredAccount] {
        var takenIDs = Set(existing.map(\.id))
        var result: [TransferredAccount] = []
        for var entry in selected {
            guard !isAlreadyPresent(entry.account, in: existing + result.map(\.account)) else { continue }
            while takenIDs.contains(entry.account.id) {
                entry.account.id = makeID()
            }
            takenIDs.insert(entry.account.id)
            result.append(entry)
        }
        return result
    }
}
