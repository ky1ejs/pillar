import PillarAuth
import PillarUI
import SwiftUI

/// The signed-out screen: one "Sign in with Google" button, with what went wrong above it. Return presses the button.
struct SignInView: View {
    let state: AuthState
    let signIn: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            // Posts letters while the sign-in is under way.
            PillarMark(height: 120, posting: state == .signingIn)
                .accessibilityHidden(true)
            PillarWordmark(height: 36)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityLabel("Pillar")
                .accessibilityAddTraits(.isHeader)
            Text("Sign in with the Google account whose mail Pillar shows.")
                .foregroundStyle(Theme.textSecondary)
            notice
            Button(action: signIn) {
                HStack {
                    if state == .signingIn { ProgressView().controlSize(.small) }
                    Text("Sign in with Google")
                }
                .frame(minWidth: 200)
                .foregroundStyle(Theme.onTint)
            }
            .buttonStyle(.borderedProminent)
            // Brass with an Ink label in both appearances, as on the iPhone.
            .tint(Theme.tintFill)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSignIn)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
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
                    .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityElement(children: .combine)
        case .signedOut(.failed(let message)):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.error)
        case .signedOut(.sessionEnded):
            Label("Your session ended. Sign in again.", systemImage: "exclamationmark.circle")
        default:
            EmptyView()
        }
    }
}

#if DEBUG
#Preview("Signed out") {
    SignInView(state: .signedOut(nil)) {}
}

#Preview("Not configured") {
    SignInView(state: .notConfigured(.missing(setting: AppConfig.Setting.clientID))) {}
}
#endif
