import Bugger
import ComposeFeature
import MailFeature
import MailWeb
import PillarAuth
import PillarAuthLive
import PillarRoot
#if DEBUG
import PillarSync
#endif
import PillarUI
import SwiftUI

@main
struct PillarApp: App {
    @State private var session: AppSession
    @State private var mail: MailModel
    @State private var composeOpener: ComposeOpener
    @State private var keptMailPages: KeptMailPages
    // periphery:ignore - nothing reads it: the app holds the monitor so it keeps watching for the network's return.
    @State private var network: NetworkMonitor
    /// Nil when the build has no service to send reports to; reporting is then off.
    private let bugger: Bugger?
    /// Dictation for the report form, on the device. Made once, since it holds an audio engine; nil while reporting
    /// is off.
    private let dictation: OnDeviceSpeechTranscriptionEngine?
    @State private var push: PushRegistration?
    @UIApplicationDelegateAdaptor(PushAppDelegate.self) private var pushDelegate
    #if DEBUG
    @State private var uiTestScenarios: UITestScenarios?
    #endif
    /// Set on entering the background, so only a return from there syncs, not the launch.
    @State private var wasInBackground = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        LaunchClock.appStarted()
        let arguments = ProcessInfo.processInfo.arguments
        let environment = ProcessInfo.processInfo.environment
        let (root, push, keptPages) = Self.makeRoot(
            arguments: arguments, info: Bundle.main.infoDictionary ?? [:], environment: environment, platform: .iPhone())
        let (session, mail) = (root.session, root.mail)
        // A report names the last sync failure's reason (status and Gmail's codes) and whether Google granted the
        // Gmail scope, so a report from a failing inbox says why it fails.
        bugger = BugReporting.make(
            arguments: arguments, info: Bundle.main.infoDictionary ?? [:], environment: environment,
            diagnostics: {
                let auth = session.auth
                return BugReporting.diagnostics(
                    gmailScopeGranted: auth.grantedScopes.map(AuthScopes.coversRequested),
                    lastSyncFailure: mail.lastFailureDiagnostic)
            })
        dictation = bugger == nil ? nil : OnDeviceSpeechTranscriptionEngine()
        _push = State(initialValue: push)
        _session = State(initialValue: session)
        _mail = State(initialValue: mail)
        _composeOpener = State(initialValue: ComposeOpener(mail: mail))
        _keptMailPages = State(initialValue: keptPages)
        _network = State(initialValue: Self.makeNetworkMonitor(session: session, mail: mail, push: push))
        #if DEBUG
        let scenarios = root.uiTestScenarios(commands: UITestScenarios.iPhoneCommands)
        if scenarios != nil { UIView.setAnimationsEnabled(false) }
        _uiTestScenarios = State(initialValue: scenarios)
        #endif
    }

    #if DEBUG
    /// Launched with `AppEnvironment.darkAppearanceArgument`: the app draws dark whatever the device's appearance.
    private static let forcesDark = ProcessInfo.processInfo.arguments.contains(AppEnvironment.darkAppearanceArgument)
    #endif

    /// Off under UI tests, which wait for animations to settle and test none of them.
    private var animatesUI: Bool {
        #if DEBUG
        return uiTestScenarios == nil
        #else
        return true
        #endif
    }

    var body: some Scene {
        WindowGroup {
            let auth = session.auth
            RootView(auth: auth, mail: mail, composeOpener: composeOpener)
                .environment(\.keptMailPages, keptMailPages)
                .task { await auth.start() }
                .onOpenURL { url in
                    // A `mailto:` link opens compose; anything else is Google's redirect.
                    if let link = MailtoLink(url) { composeOpener.open(link) } else { auth.handle(url) }
                }
                // A session in place (sign-in, or a launch that restores one): register for silent pushes.
                .onChange(of: auth.isSignedIn, initial: true) { _, signedIn in
                    if signedIn { push?.signedIn() } else { push?.retry(isSignedIn: false) }
                }
                // A new sign-in (a UI test's scenario switch) starts the views afresh, and runs its start().
                .id(session.generation)
                .environment(\.pillarAnimates, animatesUI)
                // Once, at the root: every sheet over the views inherits it. `RootView` stops the app if it is missing.
                .installsMailRedaction()
                #if DEBUG
                // Applies to the window, so sheets over the root draw dark too.
                .preferredColorScheme(Self.forcesDark ? .dark : nil)
                #endif
                // Outside the `id` above, so a report being written survives a UI test's scenario switch. Shake and
                // screenshot open it behind a "Found a bug?" bar; Settings opens it from a button. The
                // reporter can add photos, which needs no permission, and dictate, which asks for speech recognition
                // and the microphone on the first use (decision 0097).
                #if DEBUG
                .background {
                    if uiTestScenarios != nil { UITestReportTrigger() }
                }
                #endif
                .buggerReporting(
                    bugger ?? .onDevice,
                    isEnabled: bugger != nil,
                    triggers: [.shake, .screenshot],
                    allowsPhotoLibrary: true,
                    speechTranscriptionEngine: dictation
                )
                #if DEBUG
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let uiTestScenarios { UITestScenarioLabel(scenarios: uiTestScenarios) }
                        if uiTestScenarios != nil {
                            StubReportLabel(stub: .shared)
                            FakeGmailSentLabel()
                            FakeGmailAttachmentsLabel()
                            FakeIconRequestsLabel()
                            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                                Text(FakeGmailServer.snoozeMutationStatus)
                                    .font(.system(size: 1))
                                    .foregroundStyle(.clear)
                                    .allowsHitTesting(false)
                                    .accessibilityIdentifier("fake-gmail-snooze-mutations")
                                Text(FakeGmailServer.hasHeldHistory ? "held" : "unheld")
                                    .font(.system(size: 1))
                                    .foregroundStyle(.clear)
                                    .allowsHitTesting(false)
                                    .accessibilityIdentifier("fake-gmail-history-state")
                            }
                        }
                    }
                }
                #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { wasInBackground = true }
            guard phase == .active else { return }
            // Back from the background: sync. The inbox syncs on its own first appearance.
            let syncs = wasInBackground
            wasInBackground = false
            Task {
                let auth = session.auth
                await auth.resume {
                    if syncs, session.auth === auth { await mail.refresh() }
                }
            }
        }
    }
}

extension PillarApp {
    /// The app's root, the push registration on it, which a sign-out ends before it erases the mail, and the kept mail
    /// pages, which it drops as it erases the mail's files.
    @MainActor
    static func makeRoot(
        arguments: [String], info: [String: Any], environment: [String: String], platform: AppPlatform
    ) -> (root: AppRoot, push: PushRegistration?, keptPages: KeptMailPages) {
        var push: PushRegistration?
        let root = AppRoot(arguments: arguments, info: info, environment: environment, platform: platform) { session, mail in
            let registration = makePush(
                session: session, mail: mail, arguments: arguments, info: info, environment: environment)
            push = registration
            return { registration?.signedOut() }
        }
        return (root, push, KeptMailPages(installHook: root.mail.setKeptPagesHook))
    }

    /// Retry Gmail and the service hand-off when the network comes back.
    @MainActor
    static func makeNetworkMonitor(
        session: AppSession, mail: MailModel, push: PushRegistration? = nil,
        watchPaths: NetworkMonitor.WatchPaths = NetworkMonitor.watchSystemPaths
    ) -> NetworkMonitor {
        NetworkMonitor(watchPaths: watchPaths) {
            let auth = session.auth
            var didRetryPush = false
            await auth.resume {
                guard session.auth === auth else { return }
                push?.retry(isSignedIn: true)
                didRetryPush = true
                await mail.refresh()
            }
            // An owed device registration can be retried even while the Keychain is unreadable.
            if session.auth === auth, !didRetryPush || !auth.isSignedIn {
                push?.retry(isSignedIn: auth.isSignedIn)
            }
        }
    }

    /// The token hand-off and the silent-push sync, which `PushAppDelegate` reaches through `PushCoordinator`.
    /// Nil where there is no service to register with.
    @MainActor
    private static func makePush(
        session: AppSession, mail: MailModel, arguments: [String], info: [String: Any], environment: [String: String]
    ) -> PushRegistration? {
        guard let service = AppEnvironment.makePushService(
            arguments: arguments, info: info, environment: environment
        ) else { return nil }
        let registration = PushRegistration(
            service: service,
            startRegistering: { UIApplication.shared.registerForRemoteNotifications() },
            stopRegistering: { UIApplication.shared.unregisterForRemoteNotifications() }
        )
        let handler = SilentPushHandler(syncer: mail.syncer) {
            let auth = session.auth
            await auth.start()
            return auth.isSignedIn
        }
        PushCoordinator.current = PushCoordinator(registration: registration, handler: handler)
        return registration
    }
}
