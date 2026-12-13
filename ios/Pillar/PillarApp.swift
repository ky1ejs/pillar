import SwiftUI

@main
struct PillarApp: App {
    @State private var session: AppSession
    @State private var network: NetworkMonitor
    #if DEBUG
    @State private var uiTestScenarios: UITestScenarios?
    #endif
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let makeAuth = { (arguments: [String]) in
            AppEnvironment.makeAuth(
                arguments: arguments,
                info: Bundle.main.infoDictionary ?? [:],
                environment: ProcessInfo.processInfo.environment,
                // Nothing is kept for the account yet. The local store clears itself here once it exists.
                // The UI tests' scenario switch (`AppSession.replace`) waits for this to finish, so keep it
                // finishing: a clear that never returns would stop every switch.
                onSignOut: {}
            )
        }
        let session = AppSession(auth: makeAuth(ProcessInfo.processInfo.arguments))
        _session = State(initialValue: session)
        // When the network returns, retry a refresh or a hand-off that waited on it.
        _network = State(initialValue: NetworkMonitor { await session.auth.resume() })
        #if DEBUG
        let scenarios = UITestScenarios.listen(arguments: ProcessInfo.processInfo.arguments) {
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
            RootView(auth: auth)
                .task { await auth.start() }
                .onOpenURL { auth.handle($0) }
                // A new sign-in (a UI test's scenario switch) starts the views afresh, and runs its start().
                .id(session.generation)
                .environment(\.pillarAnimates, animatesUI)
                #if DEBUG
                .overlay(alignment: .topLeading) {
                    if let uiTestScenarios { UITestScenarioLabel(scenarios: uiTestScenarios) }
                }
                #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await session.auth.resume() }
            }
        }
    }
}
