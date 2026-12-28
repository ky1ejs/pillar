import Foundation
import MailFeature
import PillarAuth
import PillarService
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
import UIKit
@testable import Pillar

@MainActor
struct RootViewTests {
    @Test func splashDismissalSkipsTheFadeWhenInboxRowsAreReady() {
        #expect(RootView.splashDismissalAnimation(animates: true, screen: .main, hasInboxRows: true) == nil)
        #expect(RootView.splashDismissalAnimation(animates: true, screen: .main, hasInboxRows: false) != nil)
        #expect(RootView.splashDismissalAnimation(animates: true, screen: .signIn, hasInboxRows: true) != nil)
        #expect(RootView.splashDismissalAnimation(animates: false, screen: .signIn, hasInboxRows: false) == nil)
    }

    @Test func viewsHaveStableAccessibilityIdentifiers() {
        // The UI tests find the views by these identifiers, so changing them breaks them.
        #expect(InboxView.ID.list == "root-view")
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
        let opener = ComposeOpener(mail: mail)
        try render(RootView(auth: auth, mail: mail, composeOpener: opener).installsMailRedaction())
        try render(MainView(auth: auth, mail: mail, composeOpener: opener))
        try render(SettingsView(auth: auth))
        try render(SplashView())
        try render(PillarMark(height: 72, posting: true))
        for state: AuthState in [
            .starting, .signingIn, .signedIn, .signedInCantRefresh, .signedOut(nil), .signedOut(.sessionEnded),
            .signedOut(.failed("Sign-in didn't finish.")), .notConfigured(.invalid(setting: AppConfig.Setting.clientID)),
        ] {
            try render(SignInView(state: state) {})
        }
    }

    /// Criterion 1 and NFR-2 at launch: the SDK's restore can wait on a token refresh from Google, and a cached
    /// inbox shows meanwhile. Only an empty store keeps the splash up.
    @Test(.timeLimit(.minutes(1)))
    func aCachedInboxShowsWhileTheLaunchRestoreWaits() async throws {
        let google = HeldRestoreGoogle()
        let secrets = InMemorySecretStore()
        secrets.keepSession()
        let auth = AuthModel(
            setup: .configured(google: google, service: FakeMailServiceClient()), secrets: secrets, onSignOut: {})
        let start = Task { await auth.start() }
        while !google.isHolding { await Task.yield() }
        defer { google.release() }
        #expect(auth.state == .starting)

        let empty = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        #expect(RootView.screen(for: auth.state, hasCachedMail: empty.hasCachedMail) == .starting)

        let store = try MailStore.inMemory()
        let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
        try store.apply(SyncBatch(
            messages: [Message(id: "m1", threadID: "t1", internalDate: Date(timeIntervalSince1970: 1_797_000_000),
                               labelIDs: [Label.inboxID], snippet: "Bulbs.",
                               headers: MessageHeaders(subject: "Garden club", from: ada))],
            historyID: "100"))
        let cached = MailModel(store: store, syncer: ScriptedSyncer())
        #expect(RootView.screen(for: auth.state, hasCachedMail: cached.hasCachedMail) == .main)
        try await assertCachedRowReceivesTouchAtAnimatedSplashDismissal(auth: auth, mail: cached)

        // A pull while the restore is out ends without a sync, so nothing says Gmail can't be reached.
        let refused = ScriptedSyncer { throw AccessTokenError.refreshUnavailable }
        let pulled = MailModel(store: store, syncer: refused)
        await MainView(auth: auth, mail: pulled, composeOpener: ComposeOpener(mail: pulled)).pullToRefresh()
        #expect(refused.calls == 0)
        #expect(pulled.syncNote == nil)

        google.release()
        await start.value
        #expect(auth.state == .signedIn)
        #expect(RootView.screen(for: auth.state, hasCachedMail: cached.hasCachedMail) == .main)
        #expect(RootView.screen(for: .signedOut(nil), hasCachedMail: true) == .signIn)
    }

    private func assertCachedRowReceivesTouchAtAnimatedSplashDismissal(auth: AuthModel, mail: MailModel) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let (dismissals, dismissal) = AsyncStream.makeStream(of: Void.self)
        let root = RootView(auth: auth, mail: mail, composeOpener: ComposeOpener(mail: mail), onSplashDismissed: {
            // Sample after SwiftUI applies the update. XCTest would wait out a fade before sending a tap.
            DispatchQueue.main.async { dismissal.finish() }
        })
        let installed = root.environment(\.pillarAnimates, true).installsMailRedaction()
        window.rootViewController = UIHostingController(rootView: installed)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        for await _ in dismissals {}
        window.layoutIfNeeded()
        let row = try #require(Self.rowTouchView(in: window), "The cached row was not mounted at splash dismissal")
        let center = CGPoint(x: row.bounds.midX, y: row.bounds.midY)
        #expect(window.hitTest(row.convert(center, to: window), with: nil) === row,
                "The cached row did not receive the hit at animated splash dismissal")
    }

    private static func rowTouchView(in view: UIView) -> RowTouchView? {
        if let row = view as? RowTouchView { return row }
        return view.subviews.lazy.compactMap { rowTouchView(in: $0) }.first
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
