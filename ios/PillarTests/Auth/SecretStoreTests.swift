import Foundation
import Testing
@testable import Pillar

/// The app's secrets sit behind `SecretStore`. Tests use `InMemorySecretStore` and never write to the real
/// Keychain (apple.md, "Platform services"); `KeychainSecretStore` is checked on a device (see the pull request).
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

@MainActor
struct AppEnvironmentTests {
    let configured: [String: Any] = [
        AppConfig.Key.clientID: "1234-abcd.apps.googleusercontent.com",
        AppConfig.Key.urlScheme: "com.googleusercontent.apps.1234-abcd",
        AppConfig.Key.serverClientID: "5678-efgh.apps.googleusercontent.com",
        AppConfig.Key.serviceBaseURL: "https://pillar.example.com",
    ]

    @Test func thisProcessIsATestHost() {
        #expect(AppEnvironment.isTestHost(ProcessInfo.processInfo.environment))
    }

    @Test func testHostRunsOnTheFakesEvenWhenConfigured() {
        // A local config with real client IDs must not make tests reach Google, the service or the Keychain.
        let auth = AppEnvironment.makeAuth(
            arguments: [],
            info: configured,
            environment: ProcessInfo.processInfo.environment,
            onSignOut: {}
        )
        #expect(auth.usesFakeGoogle)
        #expect(!auth.keepsSecretsInTheAppKeychain)
    }

    @Test func appOutsideTestsUsesGoogleAndTheKeychain() {
        // The real Google client isn't built: the factory the app passes by default builds `GoogleSDKClient`,
        // which sets up GIDSignIn's shared instance (Keychain and UserDefaults). This one records the call.
        var asked: [GoogleConfig] = []
        let auth = AppEnvironment.makeAuth(arguments: [], info: configured, environment: [:], onSignOut: {}) {
            asked.append($0)
            return FakeGoogleSignInClient()
        }
        #expect(asked.map(\.clientID) == ["1234-abcd.apps.googleusercontent.com"])
        #expect(asked.map(\.serverClientID) == ["5678-efgh.apps.googleusercontent.com"])
        // The store is the app's Keychain service. Building it touches nothing; the model isn't started.
        #expect(auth.keepsSecretsInTheAppKeychain)
    }

    @Test func testHostNeverAsksForTheGoogleClient() {
        var asked = 0
        _ = AppEnvironment.makeAuth(
            arguments: [],
            info: configured,
            environment: ProcessInfo.processInfo.environment,
            onSignOut: {}
        ) { _ in
            asked += 1
            return FakeGoogleSignInClient()
        }
        #expect(asked == 0)
    }
}
