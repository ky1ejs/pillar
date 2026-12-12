import SwiftUI

/// The app's root: the sign-in screen when signed out, the main view when signed in.
struct RootView: View {
    let auth: AuthModel

    var body: some View {
        switch auth.state {
        case .signedIn, .signedInCantRefresh:
            MainView(auth: auth)
        case .starting:
            ProgressView()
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
            VStack(spacing: 12) {
                Image(systemName: "tray")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(Self.title)
                    .font(.largeTitle.bold())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
