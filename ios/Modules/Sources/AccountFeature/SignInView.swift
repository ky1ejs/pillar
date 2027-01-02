import PillarAuth
import PillarUI
import SwiftUI

/// The signed-out screen: one "Sign in with Google" button, with what went wrong above it.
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
            Spacer()
            // Posts letters while the sign-in is under way.
            PillarMark(height: 88, posting: state == .signingIn)
                .accessibilityHidden(true)
            PillarWordmark(height: 36)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityLabel("Pillar")
                .accessibilityAddTraits(.isHeader)
            Text("Sign in with the Google account whose mail Pillar shows.")
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.textSecondary)
            Spacer()
            notice
            Button(action: signIn) {
                HStack {
                    if state == .signingIn { ProgressView() }
                    Text("Sign in with Google")
                }
                .frame(maxWidth: .infinity)
                .foregroundStyle(Theme.onTint)
            }
            .buttonStyle(.borderedProminent)
            // Brass with an Ink label in both appearances: the accent's text shades are too dark or too light to fill
            // a button.
            .tint(Theme.tintFill)
            .controlSize(.large)
            .disabled(!canSignIn)
            .accessibilityIdentifier(ID.button)
        }
        .padding(24)
        .background(Theme.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ID.view)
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
                    .font(.footnote)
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
