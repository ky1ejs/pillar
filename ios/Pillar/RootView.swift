import SwiftUI

/// The app's root: the sign-in screen when signed out, the main view when signed in, under the splash while the
/// sign-in starts.
struct RootView: View {
    let auth: AuthModel
    @Environment(\.pillarAnimates) private var pillarAnimates
    @State private var firstLetterPosted = false

    var body: some View {
        ZStack {
            content
            if showsSplash {
                SplashView { firstLetterPosted = true }
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(pillarAnimates ? .easeOut(duration: 0.25) : nil, value: showsSplash)
    }

    /// The splash stays while the sign-in starts, and until its first letter is in the box, so the animation is
    /// never cut off mid-fall. That holds a fast start back by at most `LetterDrop.fall`.
    private var showsSplash: Bool {
        auth.state == .starting || !firstLetterPosted
    }

    @ViewBuilder private var content: some View {
        switch auth.state {
        case .signedIn, .signedInCantRefresh:
            MainView(auth: auth)
        case .starting:
            Theme.background.ignoresSafeArea()
        case .notConfigured, .signedOut, .signingIn:
            SignInView(state: auth.state) {
                Task { await auth.signIn() }
            }
        }
    }
}

/// The signed-in screen. A placeholder until the inbox exists.
struct MainView: View {
    let auth: AuthModel
    @State private var showsSettings = false

    /// The accessibility identifier UI tests find the main view by.
    static let accessibilityIdentifier = "root-view"
    static let settingsButton = "settings-button"

    static let title = "Pillar"

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                PillarMark(height: 72)
                    .accessibilityHidden(true)
                Text(Self.title)
                    .font(.largeTitle.bold())
                    .foregroundStyle(Theme.textPrimary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(Self.accessibilityIdentifier)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showsSettings = true }
                        .accessibilityIdentifier(Self.settingsButton)
                }
            }
            .sheet(isPresented: $showsSettings) {
                SettingsView(auth: auth)
            }
        }
    }
}
