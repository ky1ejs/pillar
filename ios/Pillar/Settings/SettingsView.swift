import AccountFeature
import Bugger
import PillarAuth
import PillarAvatars
import PillarUI
import SwiftUI

/// A minimal settings screen: whether Google and the mail service have the sign-in, the offer to show contacts' photos,
/// and sign-out.
struct SettingsView: View {
    let auth: AuthModel
    /// Nil where the app has no Contacts, which hides their section.
    var contactPhotos: ContactPhotos?
    @Environment(\.dismiss) private var dismiss
    /// Nil while reporting is off, which hides the button.
    @Environment(\.buggerReport) private var buggerReport
    @AppStorage(ThreadActionsSide.key) private var actionsSide = ThreadActionsSide.right

    enum ID {
        static let view = "settings-view"
        static let close = "settings-close"
        static let reportBug = "report-bug-button"
        static let actionsSide = "thread-actions-side"
    }

    var body: some View {
        NavigationStack {
            List {
                AccountSections(auth: auth)
                    .listRowBackground(Theme.surface)
                Section("Archive and Trash buttons") {
                    Picker("Side", selection: $actionsSide) {
                        Text("Left").tag(ThreadActionsSide.left)
                        Text("Right").tag(ThreadActionsSide.right)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier(ID.actionsSide)
                }
                .listRowBackground(Theme.surface)
                ContactPhotosSection(contactPhotos: contactPhotos)
                    .listRowBackground(Theme.surface)
                if let buggerReport {
                    Section("Feedback") {
                        Button("Report a bug") { buggerReport() }
                            .accessibilityIdentifier(ID.reportBug)
                    }
                    .listRowBackground(Theme.surface)
                }
                SignOutSection(auth: auth) { dismiss() }
                    .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier(ID.close)
                }
            }
        }
        .accessibilityIdentifier(ID.view)
    }
}
