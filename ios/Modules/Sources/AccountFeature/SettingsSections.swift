import PillarAuth
import PillarAvatars
import PillarContacts
import PillarUI
import SwiftUI

/// Accessibility identifiers the UI tests find these sections' parts by.
enum SettingsID {
    static let signOut = "sign-out-button"
    static let handOff = "service-hand-off"
    static let linkService = "link-service-button"
    static let session = "google-session"
    static let showPhotos = "show-contact-photos"
    static let photosOff = "contact-photos-off"
}

/// What the sections call the device and its own settings.
private enum Device {
    #if os(macOS)
    static let name = "this Mac"
    static let settings = "System Settings"
    #else
    static let name = "this iPhone"
    static let settings = "iOS Settings"
    #endif
}

/// The sections of Settings about the account: what stands between Pillar and Google, if anything, and whether the mail
/// service has the sign-in, with Link when it doesn't.
public struct AccountSections: View {
    let auth: AuthModel

    public init(auth: AuthModel) {
        self.auth = auth
    }

    public var body: some View {
        if auth.isWaitingForKeychain {
            Section("Google") {
                Text("Pillar can't read its saved sign-in yet. It tries again when you come back to the app.")
                    .accessibilityIdentifier(SettingsID.session)
            }
        } else if auth.state == .signedInCantRefresh {
            Section("Google") {
                Text("Google can't be reached right now. Pillar tries again when the network is back.")
                    .accessibilityIdentifier(SettingsID.session)
            }
        }
        Section("Mail service") {
            Text(Self.describe(auth.handOff))
                .accessibilityIdentifier(SettingsID.handOff)
            if case .notLinked = auth.handOff {
                Button("Link the mail service") {
                    Task { await auth.linkService() }
                }
                // Google's sheet takes a moment to cover this; a second tap mustn't start a second Link.
                .disabled(auth.isLinking)
                .accessibilityIdentifier(SettingsID.linkService)
            }
        }
    }

    static func describe(_ handOff: HandOffState) -> String {
        switch handOff {
        case .idle: "Signed in on \(Device.name)."
        case .sending: "Handing the sign-in to the mail service…"
        case .delivered: "The mail service has the sign-in."
        case .owed: "The mail service couldn't be reached. Pillar keeps trying for a few minutes."
        case .notLinked(let reason):
            "The mail service isn't linked to this sign-in, so it can't watch for new mail. \(reason) "
                + "Mail on \(Device.name) still works. Linking shows Google's sign-in again."
        }
    }
}

/// The offer to show contacts' photos: the one place that asks for Contacts for the avatars (decision 0108). Once allowed
/// there is nothing to offer.
public struct ContactPhotosSection: View {
    let contactPhotos: ContactPhotos?

    /// - Parameter contactPhotos: nil where the app has no Contacts, which hides the section.
    public init(contactPhotos: ContactPhotos?) {
        self.contactPhotos = contactPhotos
    }

    public var body: some View {
        if let contactPhotos, !contactPhotos.access.canRead {
            Section("Contacts") {
                if contactPhotos.access == .notAsked {
                    Button("Show contact photos") {
                        Task { await contactPhotos.requestAccess() }
                    }
                    .accessibilityIdentifier(SettingsID.showPhotos)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show contact photos")
                        Text("Off. To turn it on, allow Contacts for Pillar in \(Device.settings).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(SettingsID.photosOff)
                }
            }
        }
    }
}

/// Sign out, which erases the account's mail (`AuthModel.signOut`).
public struct SignOutSection: View {
    let auth: AuthModel
    let onSignedOut: () -> Void

    /// - Parameter onSignedOut: called once the mail is erased.
    public init(auth: AuthModel, onSignedOut: @escaping () -> Void = {}) {
        self.auth = auth
        self.onSignedOut = onSignedOut
    }

    public var body: some View {
        Section {
            Button("Sign out", role: .destructive) {
                Task {
                    await auth.signOut()
                    onSignedOut()
                }
            }
            .tint(Theme.error)
            .accessibilityIdentifier(SettingsID.signOut)
        }
    }
}
