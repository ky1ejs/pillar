# Signing in with a real account on a Mac build from Xcode

The scheme `PillarMac-FakeMail` needs none of this: it runs on made-up mail with no account. A real sign-in needs a build signed with an Apple developer team, because macOS lets only such a build add to the Keychain (decision [0195](decisions/0195-the-mac-app-keeps-its-sign-in-in-the-data-protection-keychain.md)).

You need:

- the Mac on macOS 27 or later, with the Xcode in `.xcode-version`;
- the Apple ID of the team that owns `dev.kylejs.pillar`, in Xcode's Settings > Accounts;
- the same four settings as the iPhone app: the bundle ID is the same, so the Google OAuth client is too;
- for the mail service, this Mac on the tailnet. Sign-in and mail work without it, and Settings offers Link later.

Then:

1. In `ios/Config/Pillar.local.xcconfig`, which git ignores, have the four `PILLAR_*` settings that `ios/Config/Pillar.xcconfig` describes, and add the team's ID, from developer.apple.com/account under Membership details:

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   ```

2. Generate the project with `scripts/generate-ios-project` (with `PILLAR_FETCH_XCODEGEN=1` in front if you have no `xcodegen`), and open `ios/Pillar.xcodeproj`.
3. Choose the scheme **PillarMac** and the destination **My Mac**, and press Run. The first time, Xcode makes a development certificate and a provisioning profile for the app, and may ask to register this Mac with the team. If it stops on signing, the target PillarMac's Signing & Capabilities tab says why and has the button that puts it right.
4. Press **Sign in with Google**. A browser window opens for Google's page; pick the account and leave the Gmail box ticked. The inbox then fills.
5. Press Command-comma for Settings. It says whether the mail service has the sign-in, and has Sign out.

If the sign-in screen says that something isn't set, it names the setting that is missing. `DEVELOPMENT_TEAM` there means that the build was signed with no team.

If it says that Pillar couldn't save the sign-in to the Keychain, Google's page worked and macOS refused the save, so the connection isn't the cause. Check three things on PillarMac's Signing & Capabilities tab: the team is the one that owns `dev.kylejs.pillar`, Xcode shows no signing error, and the provisioning profile allows Keychain Sharing. Then build and sign in again.

This build has the bundle ID of a Pillar installed from TestFlight, so the two share their mail on this Mac and their sign-in. Signing out of one erases the other's mail. Quit one before you run the other.
