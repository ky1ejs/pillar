import Foundation
import Security
import Testing
@testable import PillarAuthLive

/// What the store asks the Keychain for, as values: no test reaches the Keychain. An installed build's items are found
/// after an update only while these stay as they are.
struct KeychainSecretStoreTests {
    @Test func itemsAreFoundByServiceAndKeyAlone() {
        let query = KeychainSecretStore(service: "service", accessGroup: nil).baseQuery("key")
        #expect(query as NSDictionary == [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "service",
            kSecAttrAccount as String: "key",
        ] as NSDictionary)
    }

    @Test func aNewItemIsReadableAfterTheFirstUnlockOnThisDeviceOnly() {
        let item = KeychainSecretStore(service: "service", accessGroup: nil).newItem(Data("one".utf8), for: "key")
        #expect(item as NSDictionary == [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "service",
            kSecAttrAccount as String: "key",
            kSecValueData as String: Data("one".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ] as NSDictionary)
    }

    /// The app's own store, as both app targets make it. These tests run on a Mac; the two above are the iPhone's queries.
    @Test func aMacsItemsAreInTheDataProtectionKeychain() throws {
        let made = keychainSecretStore(service: "service", accessGroup: nil)
        let store = try #require(made as? KeychainSecretStore)
        for query in [store.baseQuery("key"), store.newItem(Data("one".utf8), for: "key")] {
            #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(query[kSecAttrService as String] as? String == "service")
            #expect(query[kSecAttrAccessGroup as String] == nil)
        }
    }

    @Test func aNamedAccessGroupIsInBoth() {
        let store = KeychainSecretStore(service: "service", accessGroup: "group")
        #expect(store.baseQuery("key")[kSecAttrAccessGroup as String] as? String == "group")
        #expect(store.newItem(Data(), for: "key")[kSecAttrAccessGroup as String] as? String == "group")
    }
}
