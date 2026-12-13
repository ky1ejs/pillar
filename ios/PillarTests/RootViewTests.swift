import PillarStore
import Testing
@testable import Pillar

@MainActor
struct RootViewTests {
    @Test func viewsHaveStableAccessibilityIdentifiers() {
        // The UI tests find the views by these identifiers, so changing them breaks them.
        #expect(MainView.accessibilityIdentifier == "root-view")
        #expect(MainView.settingsButton == "settings-button")
        #expect(SignInView.ID.view == "sign-in-view")
        #expect(SignInView.ID.button == "sign-in-button")
        #expect(SignInView.ID.error == "sign-in-error")
        #expect(SignInView.ID.notConfigured == "sign-in-not-configured")
        #expect(SettingsView.ID.signOut == "sign-out-button")
        #expect(SettingsView.ID.handOff == "service-hand-off")
        #expect(SettingsView.ID.linkService == "link-service-button")
        #expect(SplashView.accessibilityIdentifier == "splash-view")
    }

    @Test func viewsBuildTheirBodies() throws {
        let auth = AuthModel(
            setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)),
            secrets: InMemorySecretStore(),
            onSignOut: {}
        )
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        _ = RootView(auth: auth, mail: mail).body
        _ = MainView(auth: auth, mail: mail).body
        _ = SettingsView(auth: auth).body
        _ = SplashView().body
        _ = PillarMark(height: 72, posting: true).body
        for state: AuthState in [
            .starting, .signingIn, .signedIn, .signedInCantRefresh, .signedOut(nil), .signedOut(.sessionEnded),
            .signedOut(.failed("Sign-in didn't finish.")), .notConfigured(.invalid(setting: AppConfig.Setting.urlScheme)),
        ] {
            _ = SignInView(state: state) {}.body
        }
    }

    @Test func settingsDescribesEveryHandOffState() {
        let states: [HandOffState] = [.idle, .sending, .delivered, .owed, .notLinked("Refused.")]
        let lines = states.map(SettingsView.describe)
        #expect(Set(lines).count == states.count)
        let notLinked = SettingsView.describe(.notLinked("Refused."))
        #expect(notLinked.contains("isn't linked"))
        #expect(notLinked.contains("Refused."))
    }
}
