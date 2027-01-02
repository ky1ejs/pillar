import AccountFeature
import AppKit
import MailFeature
import PillarAuth
import PillarAvatars
import PillarContacts
import PillarRoot
import PillarService
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
@testable import PillarMac

/// The sign-in's states as the Mac's two windows show them, and what the buttons in them do. In `MacRootTests`, whose launches
/// start the one fake Gmail.
extension MacRootTests {
    /// The main window and Settings on one launch, as the app has them.
    private func windows(_ root: AppRoot) -> (main: TestWindow, settings: TestWindow) {
        (TestWindow(MainWindowView(session: root.session, mail: root.mail)),
         TestWindow(SettingsView(session: root.session, mail: root.mail)))
    }

    // MARK: Signed out

    @Test func aFailedSignInSaysWhyAndCanBeTriedAgain() async throws {
        defer { cleanUp() }
        let (main, settings) = windows(launch("sign-in-fails"))
        defer { main.close(); settings.close() }
        try await eventually { main.isEnabled("sign-in-button") == true }
        #expect(!main.text.contains("Couldn't reach Google"))

        #expect(main.press("sign-in-button"))

        try await eventually(seen: { main.text }) { main.text.contains("Couldn't reach Google") }
        #expect(main.isEnabled("sign-in-button") == true)
        #expect(settings.text.contains("You're not signed in."), "\(settings.text)")
        #expect(settings.isEnabled("sign-out-button") == nil)
    }

    @Test func aBuildThatIsNotConfiguredSaysWhatToSet() async throws {
        defer { cleanUp() }
        let (main, settings) = windows(launch("not-configured"))
        defer { main.close(); settings.close() }

        try await eventually(seen: { main.text }) { main.text.contains("Sign-in isn't configured in this build.") }

        #expect(main.text.contains("PILLAR_GOOGLE_IOS_CLIENT_ID isn't set."))
        #expect(main.isEnabled("sign-in-button") == false)
        #expect(settings.text.contains("You're not signed in."), "\(settings.text)")
    }

    /// This test's own build is signed with no team, so macOS would refuse what it added to the Keychain.
    @Test func aConfiguredBuildSignedWithNoTeamSaysSoAndReachesNothing() async throws {
        defer { cleanUp() }
        var asked: [String] = []
        let root = PillarMacApp.makeRoot(
            arguments: [], info: configuredInfo, environment: [:],
            platform: .mac(
                makeGoogle: { _ in asked.append("Google"); return FakeGoogleSignInClient() },
                makeSecrets: { _, _ in asked.append("Keychain"); return InMemorySecretStore() }, folders: { files }))

        await root.session.auth.start()

        #expect(root.session.auth.state == .notConfigured(.missing(setting: "DEVELOPMENT_TEAM")))
        #expect(asked == [])
    }

    // MARK: Signed in

    @Test func settingsSignsOutAndLeavesNoWindowShowingMail() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (main, settings) = windows(root)
        defer { main.close(); settings.close() }
        try await eventually { main.lists.contains(Self.fixture.count) }
        let subjects = root.mail.threads.map(\.subject)
        let inbox = try #require(main.tables.last)
        try await eventually { try zip(main.labels(ofRowsIn: inbox), subjects).allSatisfy { $0.contains($1) } }
        #expect(settings.text.contains("The mail service has the sign-in."), "\(settings.text)")
        // What doesn't work on the Mac isn't offered.
        #expect(!settings.text.contains("contact photos") && !settings.text.contains("Report a bug"))

        #expect(settings.press("sign-out-button"))

        try await eventually(seen: { main.text }) { main.isEnabled("sign-in-button") == true && main.lists.isEmpty }
        try await eventually(seen: { settings.text }) { settings.text.contains("You're not signed in.") }
        #expect(root.session.auth.state == .signedOut(nil))
        for window in [main, settings] {
            #expect(!subjects.contains(where: window.text.contains), "\(window.text)")
        }
        #expect(settings.isEnabled("sign-out-button") == nil)
        // The erase ends after the screens change.
        try await eventually { try root.mail.threads.isEmpty && root.mail.store.historyID() == nil }
    }

    @Test func aCodeTheServiceRefusedCanBeLinkedAgainFromSettings() async throws {
        defer { cleanUp() }
        let root = launch("signed-out", service: "refuses")
        let (main, settings) = windows(root)
        defer { main.close(); settings.close() }
        try await eventually { main.isEnabled("sign-in-button") == true }
        #expect(main.press("sign-in-button"))

        // The mail is there all the same.
        try await eventually { main.lists.contains(Self.fixture.count) }
        try await eventually(seen: { settings.text }) { settings.isEnabled("link-service-button") == true }
        #expect(settings.text.contains("The mail service refused this sign-in (code_rejected). Mail on this Mac still works."))

        #expect(settings.press("link-service-button"))

        try await eventually(seen: { settings.text }) { settings.text.contains("The mail service has the sign-in.") }
        #expect(settings.isEnabled("link-service-button") == nil)
    }

    @Test func aSignInWithoutTheGmailScopeAsksForItThenSyncs() async throws {
        defer { cleanUp() }
        let root = launch("gmail-scope-missing")
        let (main, settings) = windows(root)
        defer { main.close(); settings.close() }
        try await eventually(seen: { main.text }) { main.isEnabled("inbox-grant-access") == true }
        #expect(root.mail.threads.isEmpty)

        #expect(main.press("inbox-grant-access"))

        try await eventually(seen: { main.text }) { main.lists.contains(Self.fixture.count) }
    }

    @Test func anOfflineLaunchKeepsTheSessionAndSaysSo() async throws {
        defer { cleanUp() }
        let root = launch("offline")
        let (main, settings) = windows(root)
        defer { main.close(); settings.close() }

        try await eventually(seen: { main.text }) { main.text.contains("Gmail can't be reached.") }

        #expect(root.session.auth.state == .signedInCantRefresh)
        #expect(main.isEnabled("sign-in-button") == nil)
        #expect(settings.text.contains("Google can't be reached right now."), "\(settings.text)")
        #expect(settings.isEnabled("sign-out-button") == true)
    }

    /// As Settings says: "Pillar tries again when the network is back."
    @Test func theSessionIsTriedAgainWhenTheNetworkIsBack() async throws {
        defer { cleanUp() }
        let google = FakeGoogleSignInClient()
        let offline = GoogleSignInClientError.unavailable(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        (google.restoreResult, google.accessTokenResult) = (.failure(offline), .failure(offline))
        let secrets = InMemorySecretStore()
        secrets.keepSession()
        let session = AppSession(auth: AuthModel(
            setup: .configured(google: google, service: FakeMailServiceClient()), secrets: secrets, onSignOut: {}))
        var report: (@Sendable (Bool) -> Void)?
        let schedule = SyncSchedule(session: session, mail: launch("signed-out").mail)
        let monitor = PillarMacApp.makeNetworkMonitor(schedule: schedule) { update in
            report = update
            return {}
        }
        defer { withExtendedLifetime(monitor) {} }
        await session.auth.start()
        #expect(session.auth.state == .signedInCantRefresh)
        (google.restoreResult, google.accessTokenResult) = (.success(true), .success("fake-access-token"))

        report?(false)
        #expect(session.auth.state == .signedInCantRefresh)
        report?(true)

        try await eventually { session.auth.state == .signedIn }
    }

    /// As Settings says: "It tries again when you come back to the app." So do Get New Mail
    /// and the inbox's Try Again.
    @Test(arguments: ["Coming forward", "Get New Mail", "Try Again"])
    func aSignInThatCantBeReadIsTriedAgain(by trigger: String) async throws {
        defer { cleanUp() }
        let google = FakeGoogleSignInClient()
        google.restoreResult = .success(true)
        let secrets = LockableSecrets()
        secrets.items.keepSession()
        secrets.isLocked.withLock { $0 = true }
        let session = AppSession(auth: AuthModel(
            setup: .configured(google: google, service: FakeMailServiceClient()), secrets: secrets, onSignOut: {}))
        let mail = launch("signed-out").mail
        let app = Phase()
        let schedule = SyncSchedule(session: session, mail: mail)
        let main = TestWindow(InPhase(app: app, content: MainWindowView(session: session, mail: mail, schedule: schedule)))
        let settings = TestWindow(SettingsView(session: session, mail: mail))
        defer { main.close(); settings.close() }
        app.phase = .active
        try await eventually(seen: { settings.text }) { settings.text.contains("Pillar can't read its saved sign-in yet.") }

        secrets.isLocked.withLock { $0 = false }
        switch trigger {
        case "Get New Mail": await schedule.resume()
        case "Try Again": try await eventually { main.press("inbox-retry") }
        default: NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        }

        try await eventually(seen: { settings.text }) { settings.text.contains("The mail service has the sign-in.") }
        try await eventually { session.auth.state == .signedIn }
    }

    // MARK: Contacts

    /// The section Settings gets once the Mac app can ask for Contacts (decision 0108).
    @Test func contactPhotosAreOfferedOnceAndExplainedWhenDenied() async throws {
        let contacts = FakeContacts()
        let window = TestWindow(Form { ContactPhotosSection(contactPhotos: ContactPhotos(contacts: contacts)) })
        let denied = TestWindow(Form { ContactPhotosSection(contactPhotos: ContactPhotos(contacts: FakeContacts(access: .denied))) })
        defer { window.close(); denied.close() }
        #expect(window.isEnabled("show-contact-photos") == true)
        #expect(contacts.requests == 0)
        #expect(denied.text.contains("To turn it on, allow Contacts for Pillar in System Settings."), "\(denied.text)")
        #expect(denied.isEnabled("show-contact-photos") == nil)

        #expect(window.press("show-contact-photos"))

        try await eventually { window.isEnabled("show-contact-photos") == nil }
        #expect(contacts.requests == 1 && contacts.access == .allowed)
    }

    // MARK: Captures

    private static let windowSize = CGSize(width: 1100, height: 720)

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func capturesOfTheAccount(appearance: NSAppearance.Name) async throws {
        defer { cleanUp() }
        let suffix = appearance == .aqua ? "light" : "dark"
        for (auth, service, name) in [
            ("sign-in-fails", "ok", "failed"), ("not-configured", "ok", "not-configured"), ("signed-in", "ok", "signed-in"),
            ("signed-out", "refuses", "not-linked"), ("offline", "ok", "offline"), ("gmail-scope-missing", "ok", "no-gmail-access"),
        ] {
            let root = launch(auth, service: service)
            await root.session.auth.start()
            await root.session.auth.signIn()
            if ["failed", "not-configured", "offline", "no-gmail-access"].contains(name) {
                try await capture(
                    MainWindowView(session: root.session, mail: root.mail).environment(\.appearsActive, true),
                    named: "window-\(name)-\(suffix)", size: Self.windowSize, appearance: appearance
                ) {
                    // A window that is signed in syncs as it shows, and says what failed once that ends.
                    if case .failed = root.mail.content { true } else { !root.session.auth.isSignedIn }
                }
            }
            if ["failed", "signed-in", "not-linked", "offline"].contains(name) {
                try capture(
                    SettingsView(session: root.session, mail: root.mail).environment(\.appearsActive, true),
                    named: "settings-\(name == "failed" ? "signed-out" : name)-\(suffix)", size: CGSize(width: 480, height: 300),
                    appearance: appearance)
            }
        }
        try capture(
            SignInView(state: .notConfigured(.missing(setting: "DEVELOPMENT_TEAM"))) {},
            named: "window-no-team-\(suffix)", size: Self.windowSize, appearance: appearance)
        try capture(
            SignInView(state: .signedOut(.sessionEnded)) {}.environment(\.appearsActive, true),
            named: "window-session-ended-\(suffix)", size: Self.windowSize, appearance: appearance)
    }
}

/// Secrets that can't be read while they are locked, as the Keychain's before the first unlock.
private final class LockableSecrets: SecretStore {
    private struct Locked: Error {}
    let items = InMemorySecretStore()
    let isLocked = Mutex(false)

    private func open() throws -> InMemorySecretStore {
        if isLocked.withLock({ $0 }) { throw Locked() }
        return items
    }

    func read(_ key: String) throws -> Data? { try open().read(key) }
    func write(_ data: Data, for key: String) throws { try open().write(data, for: key) }
    func delete(_ key: String) throws { try open().delete(key) }
}

/// The window's phase, which a window of a test's own never learns. It says nothing of whether the app is in front.
@MainActor @Observable
private final class Phase {
    var phase = ScenePhase.inactive
}

private struct InPhase<Content: View>: View {
    let app: Phase
    let content: Content

    var body: some View { content.environment(\.scenePhase, app.phase) }
}
