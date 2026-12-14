import Bugger
import SwiftUI

/// A minimal settings screen: whether Google and the mail service have the sign-in, and sign-out.
struct SettingsView: View {
    let auth: AuthModel
    @Environment(\.dismiss) private var dismiss
    /// Nil while reporting is off, which hides the button.
    @Environment(\.buggerReport) private var buggerReport

    enum ID {
        static let view = "settings-view"
        static let signOut = "sign-out-button"
        static let handOff = "service-hand-off"
        static let linkService = "link-service-button"
        static let session = "google-session"
        static let reportBug = "report-bug-button"
    }

    var body: some View {
        NavigationStack {
            List {
                if auth.isWaitingForKeychain {
                    Section("Google") {
                        Text("Pillar can't read its saved sign-in yet. It tries again when you come back to the app.")
                            .accessibilityIdentifier(ID.session)
                    }
                    .listRowBackground(Theme.surface)
                } else if auth.state == .signedInCantRefresh {
                    Section("Google") {
                        Text("Google can't be reached right now. Pillar tries again when the network is back.")
                            .accessibilityIdentifier(ID.session)
                    }
                    .listRowBackground(Theme.surface)
                }
                Section("Mail service") {
                    Text(Self.describe(auth.handOff))
                        .accessibilityIdentifier(ID.handOff)
                    if case .notLinked = auth.handOff {
                        Button("Link the mail service") {
                            Task { await auth.linkService() }
                        }
                        // Google's sheet takes a moment to cover this; a second tap mustn't start a second Link.
                        .disabled(auth.isLinking)
                        .accessibilityIdentifier(ID.linkService)
                    }
                }
                .listRowBackground(Theme.surface)
                if let buggerReport {
                    Section("Feedback") {
                        Button("Report a bug") { buggerReport() }
                            .accessibilityIdentifier(ID.reportBug)
                    }
                    .listRowBackground(Theme.surface)
                }
                Section {
                    Button("Sign out", role: .destructive) {
                        Task {
                            await auth.signOut()
                            dismiss()
                        }
                    }
                    .tint(Theme.error)
                    .accessibilityIdentifier(ID.signOut)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .accessibilityIdentifier(ID.view)
    }

    static func describe(_ handOff: HandOffState) -> String {
        switch handOff {
        case .idle: "Signed in on this iPhone."
        case .sending: "Handing the sign-in to the mail service…"
        case .delivered: "The mail service has the sign-in."
        case .owed: "The mail service couldn't be reached. Pillar keeps trying for a few minutes."
        case .notLinked(let reason):
            "The mail service isn't linked to this sign-in, so it can't watch for new mail. \(reason) "
                + "Mail on this iPhone still works. Linking shows Google's sign-in again."
        }
    }
}
