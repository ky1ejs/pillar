import PillarAuth
import PillarUI
import SwiftUI

/// The signed-out screen: one "Sign in with Google" button, with what went wrong above it. In a Mac's window it stands in the
/// middle, and Return presses the button.
public struct SignInView: View {
    let state: AuthState
    let signIn: () -> Void

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let view = "sign-in-view"
        static let button = "sign-in-button"
        static let error = "sign-in-error"
        static let notConfigured = "sign-in-not-configured"
    }

    public init(state: AuthState, signIn: @escaping () -> Void) {
        self.state = state
        self.signIn = signIn
    }

    public var body: some View {
        VStack(spacing: 16) {
            if Look.fillsTheScreen { Spacer() }
            // Posts letters while the sign-in is under way.
            PillarMark(height: Look.markHeight, posting: state == .signingIn)
                .accessibilityHidden(true)
            PillarWordmark(height: 36)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityLabel("Pillar")
                .accessibilityAddTraits(.isHeader)
            Text("Sign in with the Google account whose mail Pillar shows.")
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.textSecondary)
            if Look.fillsTheScreen { Spacer() }
            notice
            Button(action: signIn) {
                HStack {
                    if state == .signingIn { ProgressView().controlSize(Look.progressSize) }
                    Text("Sign in with Google")
                }
                .frame(minWidth: Look.buttonWidth, maxWidth: Look.fillsTheScreen ? .infinity : nil)
                .foregroundStyle(canSignIn ? Theme.onTint : Look.disabledLabel)
            }
            .buttonStyle(.borderedProminent)
            // Brass with an Ink label in both appearances: the accent's text shades are too dark or too light to fill
            // a button.
            .tint(Theme.tintFill)
            .controlSize(.large)
            #if os(macOS)
            .keyboardShortcut(.defaultAction)
            #endif
            .disabled(!canSignIn)
            .accessibilityIdentifier(ID.button)
        }
        .padding(24)
        #if os(macOS)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
        .background(Theme.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ID.view)
    }

    private enum Look {
        #if os(macOS)
        static let fillsTheScreen = false
        static let markHeight: CGFloat = 120
        static let progressSize = ControlSize.small
        static let buttonWidth: CGFloat? = 200
        static let detailFont = Font.body
        /// Ink can't be read on a disabled button's dark grey.
        static let disabledLabel = Theme.textSecondary
        #else
        static let fillsTheScreen = true
        static let markHeight: CGFloat = 88
        static let progressSize = ControlSize.large
        static let buttonWidth: CGFloat? = nil
        static let detailFont = Font.footnote
        static let disabledLabel = Theme.onTint
        #endif
    }

    private var canSignIn: Bool {
        if case .signedOut = state { return true }
        return false
    }

    @ViewBuilder private var notice: some View {
        switch state {
        case .notConfigured(let problem):
            VStack(spacing: 4) {
                Text("Sign-in isn't configured in this build.")
                    .font(.headline)
                Text("\(problem.detail) Set it in ios/Config/Pillar.local.xcconfig.")
                    .font(Look.detailFont)
                    .foregroundStyle(Theme.textSecondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(ID.notConfigured)
        case .signedOut(.failed(let message)):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.error)
                .accessibilityIdentifier(ID.error)
        case .signedOut(.sessionEnded):
            Label("Your session ended. Sign in again.", systemImage: "exclamationmark.circle")
                .accessibilityIdentifier(ID.error)
        default:
            EmptyView()
        }
    }
}

#if DEBUG
#Preview("Signed out") {
    SignInView(state: .signedOut(nil)) {}
}

#Preview("Failed") {
    // The message the model builds for the `sign-in-fails` fake: no network.
    SignInView(state: .signedOut(AuthModel.notice(
        for: .unavailable(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
    ))) {}
}

#Preview("Not configured") {
    SignInView(state: .notConfigured(.missing(setting: AppConfig.Setting.clientID))) {}
}
#endif
