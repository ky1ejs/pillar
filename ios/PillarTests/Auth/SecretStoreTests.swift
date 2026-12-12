import Foundation
import Testing
@testable import Pillar

struct SecretStoreTests {
    @Test func keychainRoundTrips() throws {
        let store = KeychainSecretStore(service: "dev.kylejs.pillar.tests.\(UUID().uuidString)")
        defer { try? store.delete("key") }

        #expect(try store.read("key") == nil)
        try store.write(Data("one".utf8), for: "key")
        #expect(try store.read("key") == Data("one".utf8))
        try store.write(Data("two".utf8), for: "key")
        #expect(try store.read("key") == Data("two".utf8))
        try store.delete("key")
        #expect(try store.read("key") == nil)
        // Deleting what isn't there is fine.
        try store.delete("key")
    }

    @Test func keychainKeepsServicesApart() throws {
        let a = KeychainSecretStore(service: "dev.kylejs.pillar.tests.\(UUID().uuidString)")
        let b = KeychainSecretStore(service: "dev.kylejs.pillar.tests.\(UUID().uuidString)")
        defer { try? a.delete("key") }

        try a.write(Data("a".utf8), for: "key")
        #expect(try b.read("key") == nil)
    }

    @Test func inMemoryRoundTrips() throws {
        let store = InMemorySecretStore()
        try store.write(Data("one".utf8), for: "key")
        #expect(try store.read("key") == Data("one".utf8))
        try store.delete("key")
        #expect(try store.read("key") == nil)
    }
}
