# 0159. The Mac upload sends the package it checked, with a build number from the clock, one run at a time

- **Date:** 2026-12-28
- **Source:** Orca task PILLAR-283, which adds the Mac app to `scripts/testflight`. The choices are the task author's, not Kyle's. Fills in [0127](0127-mac-builds-reach-kyle-through-testflight-with-the-iphone-apps-bundle-id.md) and [0128](0128-three-workflows-change-for-the-mac-app.md), and keeps [0031](0031-testflight-signs-with-match.md)'s signing. The iPhone app's upload doesn't change.

**Context.** The iPhone app is exported and uploaded by one `xcodebuild -exportArchive`, so no file exists in between to check, and Xcode picks the build number during the upload. 0127 has the Mac artifact checked before it is uploaded, and a Mac App Store upload is an installer package, signed apart from the app in it.

**Choice 1: export to a file, check it, upload that file.** `xcodebuild -exportArchive` writes the package with `destination` `export`, and `xcrun altool --upload-package` uploads it with the same App Store Connect key, read from the key file. The archived app is checked before the export. After it, the package's signature is checked, and so is the app in the package, since Xcode signs the app again for the export.

**Choice 2: the script sets the Mac build number, from the UTC date and time.** Xcode's managed number belongs to its own upload, so a package exported to a file doesn't get one. The number is `YYYYMMDD.N`, where N is the hour and minute as one integer: `20261228.1910` for 19:10, `20261228.7` for 00:07.

- **It only goes up**, which Apple asks of a Mac app across every version, not only within one ([TN2420](https://developer.apple.com/library/archive/technotes/tn2420/_index.html)). It is within the note's limits, three integers and 18 characters.
- **It needs no answer from Apple** and no commit in the repo. The same scheme works on the runner and on a Mac.
- **The two platforms' numbers are separate.** App Store Connect keeps a version's builds per platform, and Xcode asks for the next free number of one platform. So the iPhone's stay as they are, small and picked by Xcode, both apps can have the same version, and neither number says which build of the other app it goes with.

**Choice 3: one Mac run at a time for each user.** match installs the profile in the user's folder, under its UUID, so two runs on one Mac share the file, and the first to end would delete it under the second. A run holds a lock and a second one stops at once, before it makes anything. For the same reason the run takes only its own keychain out of the search list, and doesn't put the old list back whole.

**Choice 4: what the entitlements are compared with.** The committed file, with the team filled in where it names `$(AppIdentifierPrefix)` as a Keychain access group will, plus the application and team identifiers with the profile's own values. `beta-reports-active` may also be there with the profile's value. Anything else is named and stops the run, also when the profile would allow it, so the app never gets a capability nobody committed.

**Alternatives.** `xcodebuild` with `destination` `upload`, as for the iPhone: Xcode would build and sign a second package after the check, and that one would be uploaded unchecked. The workflow's run number as the build number: it has no value on a Mac, and starts again if the workflow is replaced. The number of commits: the runner's checkout holds one commit.

**What it costs.** Two ways to upload, one for each app. A Mac build number says when it was made and not how many came before. Two uploads in the same minute from two machines would clash, and App Store Connect would refuse the second.

**Reopen if (proposed).** App Store Connect refuses the number; `altool` goes away or stops taking an API key; or Xcode can upload a package it exported before.
