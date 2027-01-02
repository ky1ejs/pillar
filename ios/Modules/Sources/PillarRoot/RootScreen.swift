import MailFeature
import PillarAuth

/// Which screen an app shows in its main window.
public enum RootScreen: Equatable, Sendable {
    /// The signed-in screen: the inbox.
    case main
    /// The sign-in is starting, with no mail to show meanwhile: the splash.
    case starting
    case signIn

    @MainActor public init(auth: AuthModel, mail: MailModel) {
        let hasCachedMail = mail.hasCachedMail && (auth.state != .starting || auth.canShowCachedMailAtLaunch)
        self.init(for: auth.state, hasCachedMail: hasCachedMail)
    }

    /// While the launch restore is out, a store with mail shows the inbox at once: the restore can wait on a token
    /// refresh from Google, and the inbox renders from the store alone (NFR-2). With no mail kept, the splash stays.
    init(for state: AuthState, hasCachedMail: Bool) {
        self = switch state {
        case .signedIn, .signedInCantRefresh: .main
        case .starting: hasCachedMail ? .main : .starting
        case .notConfigured, .signedOut, .signingIn: .signIn
        }
    }
}
