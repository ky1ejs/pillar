import Foundation
import PillarAuth
import Security

/// Secrets in the Keychain, as `KeychainSecretStore` keeps them. The caller names where, since what a target may
/// open is its own entitlements' to say.
/// - Parameters:
///   - service: the Keychain service the items live under. Changing it loses what an installed build kept.
///   - accessGroup: the Keychain access group, or nil for the target's own default group.
///
/// On a Mac the items are in the data protection keychain, as Google's SDK keeps its own (decision 0195), which only a target
/// signed with a Keychain access group may add to.
public func keychainSecretStore(service: String, accessGroup: String?) -> any SecretStore {
    #if os(macOS)
    KeychainSecretStore(service: service, accessGroup: accessGroup, asksForDataProtection: true)
    #else
    KeychainSecretStore(service: service, accessGroup: accessGroup)
    #endif
}

/// Generic-password items under one Keychain service, readable after the first unlock, on this device only.
struct KeychainSecretStore: SecretStore {
    var service: String
    var accessGroup: String?
    /// Names the data protection keychain in each query. A Mac uses its older file-based one otherwise. An iPhone has no
    /// other, and its queries stay as installed builds wrote their items with.
    var asksForDataProtection = false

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
            let added = SecItemAdd(newItem(data, for: key) as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        default:
            throw KeychainError(status: status)
        }
    }

    func delete(_ key: String) throws {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    /// What `SecItemAdd` gets for a key with no item yet.
    func newItem(_ data: Data, for key: String) -> [String: Any] {
        var item = baseQuery(key)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return item
    }

    /// What finds a key's item. With no access group it names none, so the Keychain looks in every group the target
    /// may open and adds to its default one.
    func baseQuery(_ key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        if asksForDataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }
}
