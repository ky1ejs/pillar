import MailFeature
import PillarAuthLive
import PillarRoot
import SwiftUI

@main
struct PillarMacApp: App {
    @State private var session: AppSession
    @State private var mail: MailModel
    // periphery:ignore - nothing reads it: the app holds the monitor so it keeps watching for the network's return.
    @State private var network: NetworkMonitor

    init() {
        let root = Self.makeRoot(
            arguments: ProcessInfo.processInfo.arguments, info: Bundle.main.infoDictionary ?? [:],
            environment: ProcessInfo.processInfo.environment, platform: .mac())
        _session = State(initialValue: root.session)
        _mail = State(initialValue: root.mail)
        _network = State(initialValue: Self.makeNetworkMonitor(session: root.session))
    }

    var body: some Scene {
        // One window, never a second copy. Closing it quits the app, as macOS does for an app with a single window.
        Window("Pillar", id: "main") {
            MainWindowView(session: session, mail: mail)
        }
        .defaultSize(width: 1100, height: 720)
        Settings {
            SettingsView(session: session, mail: mail)
        }
    }

    /// Tries Google and the mail service again for the session when the network comes back. It syncs no mail.
    static func makeNetworkMonitor(
        session: AppSession, watchPaths: NetworkMonitor.WatchPaths = NetworkMonitor.watchSystemPaths
    ) -> NetworkMonitor {
        NetworkMonitor(watchPaths: watchPaths) { await session.auth.resume() }
    }

    /// The app's root. A sign-out erases the mail and its files through it, as on the iPhone, and has nothing of the Mac's
    /// own to end first: there is no push registration, compose or kept mail page. Whatever adds one ends it here, or sets
    /// its hook on the mail (`MailModel.setComposeHooks`, `setKeptPagesHook`).
    static func makeRoot(
        arguments: [String], info: [String: Any], environment: [String: String], platform: AppPlatform
    ) -> AppRoot {
        AppRoot(
            arguments: arguments, info: info, environment: environment, platform: platform, endsAtSignOut: { _, _ in {} })
    }
}
