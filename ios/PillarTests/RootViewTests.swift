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
    }

    @Test func viewsBuildTheirBodies() {
        let auth = AuthModel(
            setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)),
            secrets: InMemorySecretStore(),
            onSignOut: {}
        )
        _ = RootView(auth: auth).body
        _ = MainView(auth: auth).body
        _ = SettingsView(auth: auth).body
        for state: AuthState in [
            .starting, .signingIn, .signedIn, .signedOut(nil), .signedOut(.sessionEnded),
            .signedOut(.failed("Sign-in didn't finish.")), .notConfigured(.invalid(setting: AppConfig.Setting.urlScheme)),
        ] {
            _ = SignInView(state: state) {}.body
        }
        #expect(MainView.title == "Pillar")
    }

    @Test func settingsDescribesEveryHandOffState() {
        let states: [HandOffState] = [.idle, .sending, .delivered, .owed, .failed("Refused.")]
        let lines = states.map(SettingsView.describe)
        #expect(Set(lines).count == states.count)
        #expect(SettingsView.describe(.failed("Refused.")) == "Refused.")
    }
}
