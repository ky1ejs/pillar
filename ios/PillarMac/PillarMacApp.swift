import MailFeature
import PillarAuthLive
import PillarRoot
import SwiftUI

@main
struct PillarMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var session: AppSession
    @State private var mail: MailModel
    @State private var schedule: SyncSchedule
    // periphery:ignore - nothing reads it: the app holds the monitor so it keeps watching for the network's return.
    @State private var network: NetworkMonitor

    init() {
        let root = Self.makeRoot(
            arguments: ProcessInfo.processInfo.arguments, info: Bundle.main.infoDictionary ?? [:],
            environment: ProcessInfo.processInfo.environment, platform: .mac())
        _session = State(initialValue: root.session)
        _mail = State(initialValue: root.mail)
        let schedule = SyncSchedule(session: root.session, mail: root.mail)
        _schedule = State(initialValue: schedule)
        _network = State(initialValue: Self.makeNetworkMonitor(schedule: schedule))
    }

    var body: some Scene {
        // Never a second copy. Closing it quits the app, unless Settings is open: the Dock icon and Window menu then reopen it.
        Window("Pillar", id: "main") {
            MainWindowView(session: session, mail: mail, schedule: schedule)
                .onAppear { delegate.openMainWindow = { openWindow(id: "main") } }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            MailboxCommands(schedule: schedule)
            CommandGroup(before: .singleWindowList) { Button("Main Window") { openWindow(id: "main") } }
        }
        Settings {
            SettingsView(session: session, mail: mail)
        }
    }

    /// Tries Google and the mail service again for the session when the network comes back, and syncs, which sends what
    /// was queued meanwhile, as the iPhone's does.
    static func makeNetworkMonitor(
        schedule: SyncSchedule, watchPaths: NetworkMonitor.WatchPaths = NetworkMonitor.watchSystemPaths
    ) -> NetworkMonitor {
        NetworkMonitor(watchPaths: watchPaths) { await schedule.networkReturned() }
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    var openMainWindow = {}

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !app.windows.contains(where: { $0.identifier?.rawValue == "main" && $0.isVisible }) { openMainWindow() }
        return true
    }
}
