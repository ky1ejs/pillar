import Foundation
import Testing
@testable import PillarAuth

/// The app's secrets sit behind `SecretStore`. Tests use `InMemorySecretStore` and never write to the real
/// Keychain (apple.md, "Platform services"); PillarAuthLiveTests checks what `KeychainSecretStore` asks it for.
struct SecretStoreTests {
    @Test func inMemoryRoundTrips() throws {
        let store = InMemorySecretStore()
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
}
