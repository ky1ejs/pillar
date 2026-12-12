import SwiftUI

/// A minimal settings screen: whether the mail service has the sign-in, and sign-out.
struct SettingsView: View {
    let auth: AuthModel
    @Environment(\.dismiss) private var dismiss

    enum ID {
        static let view = "settings-view"
        static let signOut = "sign-out-button"
        static let handOff = "service-hand-off"
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Mail service") {
                    Text(Self.describe(auth.handOff))
                        .accessibilityIdentifier(ID.handOff)
                }
                Section {
                    Button("Sign out", role: .destructive) {
                        Task {
                            await auth.signOut()
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier(ID.signOut)
                }
            }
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
        case .owed: "The mail service couldn't be reached. Pillar hands it the sign-in at the next launch."
        case .failed(let message): message
        }
    }
}
