import Bugger
import PillarSync
import SwiftUI

@main
struct PillarApp: App {
    @State private var session: AppSession
    @State private var mail: MailModel
    // periphery:ignore - nothing reads it: the app holds the monitor so it keeps watching for the network's return.
    @State private var network: NetworkMonitor
    /// Nil when the build has no service to send reports to; reporting is then off.
    private let bugger: Bugger?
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
        // Sign-out erases the store. The hook runs only after launch, by when the mail model is set.
        let signOut = SignOutRelay()
        let makeAuth = { (arguments: [String]) in
            AppEnvironment.makeAuth(
                arguments: arguments,
                info: Bundle.main.infoDictionary ?? [:],
                environment: environment,
                // The UI tests' scenario switch (`AppSession.replace`) waits for this to finish, so keep it
                // finishing: a clear that never returns would stop every switch.
                onSignOut: { await signOut.mail?.eraseAll() }
            )
        }
        let session = AppSession(auth: makeAuth(arguments))
        // The session hands on the current sign-in's tokens, so a UI test's scenario switch reaches the mail too.
        let mail = AppEnvironment.makeMail(arguments: arguments, environment: environment, tokens: session)
        signOut.mail = mail
        bugger = BugReporting.make(arguments: arguments, info: Bundle.main.infoDictionary ?? [:], environment: environment)
        _session = State(initialValue: session)
        _mail = State(initialValue: mail)
        // When the network returns, retry a refresh or a hand-off that waited on it.
        _network = State(initialValue: NetworkMonitor { await session.auth.resume() })
        #if DEBUG
        let scenarios = UITestScenarios.listen(arguments: arguments) {
            await session.replace(with: makeAuth($0))
        }
        if scenarios != nil { UIView.setAnimationsEnabled(false) }
        _uiTestScenarios = State(initialValue: scenarios)
        #endif
    }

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
            RootView(auth: auth, mail: mail)
                .task { await auth.start() }
                .onOpenURL { auth.handle($0) }
                // A new sign-in (a UI test's scenario switch) starts the views afresh, and runs its start().
                .id(session.generation)
                .environment(\.pillarAnimates, animatesUI)
                // Outside the `id` above, so a report being written survives a UI test's scenario switch. Shake and
                // screenshot open it behind a "Found a bug?" bar; Settings opens it from a button. No photo library
                // and no speech engine, so Bugger needs no permission from the reporter.
                .buggerReporting(
                    bugger ?? .onDevice,
                    isEnabled: bugger != nil,
                    triggers: [.shake, .screenshot],
                    allowsPhotoLibrary: false
                )
                #if DEBUG
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let uiTestScenarios { UITestScenarioLabel(scenarios: uiTestScenarios) }
                        if uiTestScenarios != nil { StubReportLabel(stub: .shared) }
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
                await auth.resume()
                if syncs, auth.isSignedIn { await mail.refresh() }
            }
        }
    }
}

/// Lets the sign-out hook, made before the mail model, reach it.
@MainActor
private final class SignOutRelay {
    var mail: MailModel?
}

/// The Gmail client's tokens come from whichever sign-in the session holds now, so a UI test's scenario switch
/// (`AppSession.replace`) doesn't leave the mail asking a signed-out model.
extension AppSession: AccessTokenProvider {
    func accessToken() async throws -> String {
        try await auth.accessToken()
    }
}
