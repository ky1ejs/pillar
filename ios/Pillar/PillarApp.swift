import SwiftUI

@main
struct PillarApp: App {
    @State private var auth: AuthModel

    init() {
        _auth = State(initialValue: AppEnvironment.makeAuth(
            arguments: ProcessInfo.processInfo.arguments,
            info: Bundle.main.infoDictionary ?? [:],
            // Nothing is kept for the account yet. The local store clears itself here once it exists.
            onSignOut: {}
        ))
    }

    var body: some Scene {
        WindowGroup {
            RootView(auth: auth)
                .task { await auth.start() }
                .onOpenURL { auth.handle($0) }
        }
    }
}
