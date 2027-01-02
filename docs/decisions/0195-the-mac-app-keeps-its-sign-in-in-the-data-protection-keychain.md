# 0195. The Mac app keeps its sign-in in the data protection keychain, and only a build signed with a team can

- **Date:** 2027-01-02
- **Source:** Orca task PILLAR-279, whose criteria ask for "the keychain access group Google Sign-In needs on macOS". The choices are the task author's, not Kyle's. Adds to the entitlements in [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md), and keeps [0127](0127-mac-builds-reach-kyle-through-testflight-with-the-iphone-apps-bundle-id.md)'s one bundle ID and [0149](0149-the-service-client-and-sign-in-are-three-modules.md)'s modules.

**Context.** A Mac has two keychains: the older file-based one, and the data protection keychain, which works as an iPhone's does and goes by access groups.

- **Google's SDK uses the data protection keychain.** GoogleSignIn 10.1.0 builds its store with no options (`GIDSignIn.m`, `sharedInstance`), and GTMAppAuth 6.1.0 then sets `kSecUseDataProtectionKeychain` in every query (`KeychainHelper.swift`, `keychainQuery(forService:)`). Its README says that an app which names no access group needs `$(AppIdentifierPrefix)$(CFBundleIdentifier)` in its `keychain-access-groups`, and so does [Google's setup page](https://developers.google.com/identity/sign-in/ios/start-integrating).
- **The group needs a provisioning profile.** Apple's TN3125 lists `keychain-access-groups` as an entitlement that macOS lets a program have only when a profile allows it, and TN3137 says the same of the data protection keychain's groups. Profiles allow every group that starts with the team's ID.

What a small sandboxed app, signed ad hoc, did on macOS 27.2:

| Signed with | At launch | Adding an item to the data protection keychain |
|---|---|---|
| the sandbox alone | runs | refused: -34018, "A required entitlement is not present" |
| the sandbox and `keychain-access-groups` | killed by the system (signal 9) | |

**Choice 1: the app's own items go in the data protection keychain too.** `keychainSecretStore` asks for it on a Mac. Apple's TN3137 calls the file-based one "on the road to deprecation", and this way the session record and Google's session are kept in one place. The service name is the Mac's own, `dev.kylejs.pillar.mac.auth`, and no access group is named, so the items are in the app's default group, as Google's are. The iPhone's queries stay as they were: installed builds find their items by them.

**Choice 2: the signing goes by whether there is a team.** `ios/Config/PillarMac.xcconfig` chooses both the identity and the entitlements file from `DEVELOPMENT_TEAM`:

| `DEVELOPMENT_TEAM` | Signed with | Entitlements file |
|---|---|---|
| not set: a fresh checkout, `scripts/test-mac`, CI's `test-mac` | ad hoc, to run on this Mac | `PillarMacNoTeam.entitlements`: sandbox, outgoing network |
| set, in `Pillar.local.xcconfig`, in Xcode or by `scripts/testflight` | the team's certificate | `PillarMac.entitlements`: the same, and the Keychain access group |

So the app still runs on fakes from a fresh checkout with no account, and the launch check still launches the sandboxed Release app. `scripts/test-mac` passes an empty team, and fails when the two files differ in anything but the group. An entitlement that needs no profile goes in both.

**Choice 3: a build that can't keep a sign-in says so.** With the four settings there and no team, Google's sign-in would go through in the browser and then fail as it saves. The app looks for the group in its own signature, and without it shows the "not configured" screen, naming `DEVELOPMENT_TEAM`, and builds neither Google's client nor the Keychain's store.

**The Mac app's entitlements now:** App Sandbox, outgoing network, and the Keychain access group in a build signed with a team.

**Alternatives.** One entitlements file with the group: no build without a team would start. None with it, since a profile also gives the app its identifier as a group: Xcode adds a profile to a Mac app only when an entitlement needs one, so a build from Xcode would have no group at all. The file-based keychain for both, through GTMAppAuth's `useFileBasedKeychain`: GoogleSignIn gives no way to pass it.

**Reopen if (proposed).** The Mac app gets an extension that needs the sign-in, which wants a group of their own; or macOS lets an app with no profile use the data protection keychain.
