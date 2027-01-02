import AccountFeature
import MailFeature
import PillarRoot
import SwiftUI

/// The Settings window (Command-comma): the account, the mail service and Sign out, or where to sign in. It shows no mail.
/// The offer of contacts' photos isn't here yet: the app can't ask for Contacts.
struct SettingsView: View {
    let session: AppSession
    let mail: MailModel

    var body: some View {
        let auth = session.auth
        Form {
            // With the main window, so the account is here whenever its mail is there.
            switch RootScreen(auth: auth, mail: mail) {
            case .main:
                AccountSections(auth: auth)
                SignOutSection(auth: auth)
            case .starting:
                Text("Pillar is starting.")
            case .signIn:
                Text("You're not signed in. Sign in from Pillar's main window.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 300)
    }
}
