import Foundation
import PillarAuth
import Testing
@testable import Pillar

@MainActor
struct AppEnvironmentTests {
    @Test func thisProcessIsATestHost() {
        #expect(AppEnvironment.isTestHost(ProcessInfo.processInfo.environment))
    }

    @Test func testHostRunsOnTheFakesEvenWhenConfigured() {
        // A local config with real client IDs must not make tests reach Google, the service or the Keychain.
        var asked = 0
        _ = AppEnvironment.makeAuth(
            arguments: [],
            info: configuredInfo,
            environment: ProcessInfo.processInfo.environment,
            onSignOut: {},
            makeGoogle: { _ in asked += 1; return FakeGoogleSignInClient() },
            makeSecrets: { _, _ in asked += 1; return InMemorySecretStore() }
        )
        #expect(asked == 0)
    }

    @Test func appOutsideTestsUsesGoogleAndTheKeychain() throws {
        // The real Google client isn't built: the factory the app passes by default sets up GIDSignIn's shared
        // instance (Keychain and UserDefaults). These record the calls.
        var googles: [GoogleConfig] = []
        var stores: [(service: String, accessGroup: String?)] = []
        _ = AppEnvironment.makeAuth(
            arguments: [], info: configuredInfo, environment: [:], onSignOut: {},
            makeGoogle: { googles.append($0); return FakeGoogleSignInClient() },
            makeSecrets: { stores.append(($0, $1)); return InMemorySecretStore() })
        #expect(googles == [try AppConfig.load(from: configuredInfo).get().google])
        // Where every installed build keeps its session. A change here signs its user out on the update.
        #expect(stores.map(\.service) == ["dev.kylejs.pillar.auth"])
        #expect(stores.map(\.accessGroup) == [nil])
        // The factory it passes by default. Building the store touches no Keychain.
        #expect("\(type(of: AppEnvironment.keychainSecrets("dev.kylejs.pillar.test", nil)))" == "KeychainSecretStore")
    }
}
