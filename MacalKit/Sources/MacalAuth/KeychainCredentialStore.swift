import Foundation
import MacalCore
import Security

public enum KeychainError: Error, Sendable, Hashable, LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
            return "Keychain error \(status): \(message)"
        case .invalidData:
            return "The Keychain item could not be decoded."
        }
    }
}

/// Stores each account's `Credential` as JSON in a generic password item:
/// service = `service`, account = the account's UUID string.
///
/// Uses the file-based login keychain. The data-protection keychain needs a
/// `keychain-access-groups` or `application-identifier` entitlement, which a Developer ID app
/// only gets through a provisioning profile; without it every call fails with
/// errSecMissingEntitlement (-34018).
public struct KeychainCredentialStore: CredentialStore {
    public static let defaultService = "de.timanthonyalexander.Macal.credentials"

    public let service: String

    public init(service: String = KeychainCredentialStore.defaultService) {
        self.service = service
    }

    public func credential(for accountID: UUID) throws -> Credential? {
        var query = baseQuery(for: accountID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.invalidData }
            do {
                return try JSONDecoder().decode(Credential.self, from: data)
            } catch {
                throw KeychainError.invalidData
            }
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func save(_ credential: Credential, for accountID: UUID) throws {
        let data = try JSONEncoder().encode(credential)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery(for: accountID) as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = baseQuery(for: accountID)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Macal (\(accountID.uuidString))"
            item[kSecAttrDescription as String] = "Macal mail account credential"
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func delete(for accountID: UUID) throws {
        let status = SecItemDelete(baseQuery(for: accountID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func baseQuery(for accountID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
        ]
    }
}
