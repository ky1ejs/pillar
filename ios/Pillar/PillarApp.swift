import SwiftUI

@main
struct PillarApp: App {
    @State private var auth: AuthModel
    @State private var network: NetworkMonitor
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let auth = AppEnvironment.makeAuth(
            arguments: ProcessInfo.processInfo.arguments,
            info: Bundle.main.infoDictionary ?? [:],
            environment: ProcessInfo.processInfo.environment,
            // Nothing is kept for the account yet. The local store clears itself here once it exists.
            onSignOut: {}
        )
        _auth = State(initialValue: auth)
        // When the network returns, retry a refresh or a hand-off that waited on it.
        _network = State(initialValue: NetworkMonitor { await auth.resume() })
    }

    var body: some Scene {
        WindowGroup {
            RootView(auth: auth)
                .task { await auth.start() }
                .onOpenURL { auth.handle($0) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await auth.resume() }
            }
        }
    }
}
