import Foundation
import Security
import Synchronization

/// Small secrets the app keeps between launches. The app's own is the iOS Keychain (NFR-10); nothing secret goes
/// in UserDefaults or the local store.
protocol SecretStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, for key: String) throws
    func delete(_ key: String) throws
}

struct KeychainError: Error, Equatable {
    // periphery:ignore - read only where Periphery can't see: by the synthesised `==`, and when the error is
    // logged or shown in a debugger, where the OSStatus says what the Keychain refused.
    var status: OSStatus
}

/// Generic-password items under one Keychain service, readable after the first unlock, on this device only.
struct KeychainSecretStore: SecretStore {
    /// The service the app's own items live under.
    static let appService = "dev.kylejs.pillar.auth"

    var service: String

    func read(_ key: String) throws -> Data? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw KeychainError(status: status)
        }
    }

    func write(_ data: Data, for key: String) throws {
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery(key) as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var add = baseQuery(key)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        default:
            throw KeychainError(status: status)
        }
    }

    func delete(_ key: String) throws {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }
}

/// Secrets in memory only, for UI tests and previews.
final class InMemorySecretStore: SecretStore {
    private let items = Mutex<[String: Data]>([:])

    func read(_ key: String) throws -> Data? {
        items.withLock { $0[key] }
    }

    func write(_ data: Data, for key: String) throws {
        items.withLock { $0[key] = data }
    }

    func delete(_ key: String) throws {
        _ = items.withLock { $0.removeValue(forKey: key) }
    }
}
