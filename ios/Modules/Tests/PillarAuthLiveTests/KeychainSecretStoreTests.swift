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

    @Test func aNamedAccessGroupIsInBoth() {
        let store = KeychainSecretStore(service: "service", accessGroup: "group")
        #expect(store.baseQuery("key")[kSecAttrAccessGroup as String] as? String == "group")
        #expect(store.newItem(Data(), for: "key")[kSecAttrAccessGroup as String] as? String == "group")
    }
}
