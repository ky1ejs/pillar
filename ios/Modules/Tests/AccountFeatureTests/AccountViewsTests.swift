import PillarAuth
import Testing
@testable import AccountFeature

/// What the views are named and say. `ios/PillarMacTests` shows them in windows, and the iPhone's UI tests on a simulator.
@MainActor
struct AccountViewsTests {
    /// The UI tests find the views by these, so changing one breaks them.
    @Test func theViewsHaveStableIdentifiers() {
        #expect(SignInView.ID.view == "sign-in-view")
        #expect(SignInView.ID.button == "sign-in-button")
        #expect(SignInView.ID.error == "sign-in-error")
        #expect(SignInView.ID.notConfigured == "sign-in-not-configured")
        #expect(SettingsID.signOut == "sign-out-button")
        #expect(SettingsID.handOff == "service-hand-off")
        #expect(SettingsID.linkService == "link-service-button")
        #expect(SettingsID.session == "google-session")
        #expect(SettingsID.showPhotos == "show-contact-photos")
        #expect(SettingsID.photosOff == "contact-photos-off")
    }

    @Test func settingsDescribesEveryHandOffState() {
        let states: [HandOffState] = [.idle, .sending, .delivered, .owed, .notLinked("Refused.")]
        let lines = states.map(AccountSections.describe)
        #expect(Set(lines).count == states.count)
        let notLinked = AccountSections.describe(.notLinked("Refused."))
        #expect(notLinked.contains("isn't linked"))
        #expect(notLinked.contains("Refused."))
        // These tests run on a Mac, and the iPhone's words are the other branch of one constant.
        #expect(notLinked.contains("Mail on this Mac still works."))
        #expect(AccountSections.describe(.idle) == "Signed in on this Mac.")
    }
}
