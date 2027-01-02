import AccountFeature
import MailFeature
import PillarRoot
import PillarUI
import SwiftUI

/// The main window: the sign-in screen when signed out, the mail when signed in.
struct MainWindowView: View {
    let session: AppSession
    let mail: MailModel
    @Environment(\.scenePhase) private var scenePhase

    /// The smallest the window gets, with room for the three columns.
    nonisolated static let minimumSize = CGSize(width: 800, height: 500)

    var body: some View {
        let auth = session.auth
        Group {
            switch RootScreen(auth: auth, mail: mail) {
            case .main:
                MailView(auth: auth, mail: mail)
            case .starting:
                SplashView()
            case .signIn:
                SignInView(state: auth.state) { Task { await auth.signIn() } }
            }
        }
        .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
        .task { await auth.start() }
        // Google's redirect, when the browser hands it to the app rather than to the sign-in's own browser session.
        .onOpenURL { auth.handle($0) }
        .onChange(of: scenePhase, initial: true) {
            // Companies in the inbox are looked up only while the app is in use (decision 0157).
            mail.domainIcons?.isActive = scenePhase == .active
        }
        // Tries the sign-in again when the app comes forward, as Settings says. The window's phase can stay active throughout.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await auth.resume() }
        }
    }
}
