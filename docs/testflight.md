# TestFlight

The TestFlight workflow (`.github/workflows/testflight.yml`) builds the iPhone app and the Mac app from main on GitHub's macOS runner, signs them with the certificates and profiles kept in a private match repo, and uploads them to TestFlight, each in a job of its own (`upload` and `upload-mac`). Decision [0029](decisions/0029-testflight-from-github-runner.md) says why it runs there and not on the mac studio, and [0031](decisions/0031-testflight-signs-with-match.md) why it signs with fastlane match.

## Uploads stay off until the setup below is done

The workflow does nothing while the repository variable `TESTFLIGHT_READY` isn't `true`. It was `true` before this signing change, and the change touches `ios/`, so its own merge starts an upload. Set it to `false` **before** the change merges, and keep it off until step 7 below, so main doesn't go red on a run that lacks the match secrets or the workflow change:

```
gh variable set TESTFLIGHT_READY --body false --repo ky1ejs/pillar
```

## When it runs

Each release uploads both apps, also when a change touches only one of them.

- On a push to main that changes `ios/` or `.xcode-version`. A change to the scripts or the workflow alone waits for the next app change, the monthly run or a run by hand.
- Every 15 minutes, at 7, 22, 37 and 52 past (the "hourly run"), to ship what a push held (below).
- At 09:23 UTC on the 1st of each month, so TestFlight always holds a build younger than its 90-day limit. GitHub turns both schedules off after 60 days with no activity in the repo.
- By hand: Actions, TestFlight, Run workflow, on main.

### At most one release an hour

A release is the UI suite with the launch check, and then the two uploads ([0146](decisions/0146-testflight-releases-at-most-once-an-hour.md)). The `decide` job runs `scripts/testflight-decide` first, on Linux, and `runner`, `ui-tests`, `upload` and `upload-mac` run only when it answers `release=true`. It reads the iPhone app's last successful upload from the deployments GitHub records for the `testflight` environment: a failed upload, or a red UI run, doesn't count, so the push that fixes one releases at once.

- **A push** releases when the last successful upload finished more than an hour ago. Otherwise it is held, in seconds, and a notice on the run names the upload that holds it and the time from which a release may run again. If GitHub's deployments can't be read, the push releases, with a warning.
- **The hourly run** releases when main's app differs from the last upload's, that upload finished more than an hour ago, by the same clock as a push, and no run since has run the UI suite to an end on main's app. No release starts within an hour of the last upload, so under steady merging releases come about every R + 60 to R + 75 minutes, where R is a release's own time: 95 to 110 for a 35-minute release, 160 to 175 for a 100-minute one (0146, "How often"). A held change ships within 15 minutes of the hour being up, an unchanged main is never shipped again, and a red main waits for the next push or a run by hand: each hourly run that holds for that reason runs the `decide` job's mark step, and the next one reads the newest run on main's app, so it knows however long main has been red. If it can't read what it needs, it releases nothing and fails, so the run shows red.
- **The monthly run and a run by hand on main** release at once, once they have the group. A run by hand on another branch releases nothing. A run by hand that waits behind a release is replaced by the next hourly run if that queues first, and the hourly run holds, so start one when no TestFlight run is in progress, or again once it ends.

A held push gets no UI run of its own: the next release runs the suite on the newest commit, covering every merge since the last one that passed.

It never runs on a pull request. One run goes at a time, and is never cancelled halfway: a push that lands during a run waits for it, and when a newer push lands too, GitHub cancels the older waiting run, whose commit then shows a cancelled TestFlight run; the newest commit's run covers it. Any run that queues replaces a waiting one, the hourly run and a run by hand included: the replaced push's change is in main's newest commit, so the run that replaced it ships it, or, if that run doesn't release (an hourly run inside the hour, or a run by hand on another branch), a later hourly run does ([0146](decisions/0146-testflight-releases-at-most-once-an-hour.md)).

### When one upload fails

`upload` and `upload-mac` start side by side once `ui-tests` has passed. Neither needs the other, so neither skips or fails the other.

- **The iPhone's upload fails:** the Mac's goes on. The run is red, and the next push that changes the app releases at once, with both uploads.
- **The Mac's upload fails:** the iPhone's goes on and the hour counts from it as usual. The run is red. The next release uploads the Mac app again; to try sooner, re-run the run's failed jobs, which repeats only `upload-mac`.
- **The run is cancelled:** GitHub cancels a whole run, so both uploads stop, except one that has finished. Nothing stays behind, since each runner is thrown away after its job.
- **`ui-tests` fails, or `TESTFLIGHT_READY` isn't `true`:** neither upload runs.

The next release waits for both jobs to end. So `upload-mac` has a limit of 35 minutes, which ends before the hour after an iPhone upload does unless the job waits long for a runner.

The `testflight` environment's deployments are the iPhone's uploads only: `upload-mac` names the environment with `deployment: false`, or `scripts/testflight-decide` would take a Mac upload for a release ([0193](decisions/0193-mac-uploads-have-no-switch-of-their-own-and-make-no-deployment.md)).

## The UI tests run first

Each run that releases starts with the `ui-tests` job, which runs the whole UI suite and then the launch check, installing and launching the Release build on the same simulator (`scripts/test-ios --ui-and-launch`), on the Mac Studio or GitHub's runner, as the `runner` job chooses ([0050](decisions/0050-macos-jobs-choose-the-mac-studio-or-github.md), [0168](decisions/0168-the-launch-check-runs-in-the-release-run-not-in-a-pull-request.md)). The `upload` and `upload-mac` jobs need it, so they run only after `ui-tests` passed for the same commit; a failed, cancelled or skipped `ui-tests` skips both ([0139](decisions/0139-testflight-runs-the-ui-suite-before-the-upload.md)). A Release build that doesn't build or launch fails `ui-tests` as a failed UI test does, and holds the upload the same way. This is where main's UI run lives, since no pull request runs the UI tests ([0137](decisions/0137-pull-requests-run-no-ui-tests-and-main-runs-them-in-ui-tests.md)): on a push to main, only when `ios/**` or `.xcode-version` changed and the push isn't held, and on the hourly run that ships a held one. A run by hand on another branch skips `ui-tests` and both uploads, so run it on main. While the Mac Studio is down, `ui-tests` waits queued for it and no upload happens; setting `MAC_CI_RUNNER` to `github` moves it to GitHub's runner. `ui-tests` runs even while `TESTFLIGHT_READY` is off, and reads no secret; only `upload` and `upload-mac` use the `testflight` environment, on GitHub's runner. Uploads come about 23 to 46 minutes after a merge that releases, up to about two hours after one that is held, and none comes while main's UI run is red.

Swift packages resolve from `ios/project.yml`'s exact pins, but their own dependencies float within their manifests' ranges until a `Package.resolved` is committed (PILLAR-31), so two uploads of the same commit can differ there.

## What it does

`scripts/testflight` does each step, and `scripts/test-testflight` tests them against stand-ins for match, Xcode and the keychain.

1. `config` writes `ios/Config/Pillar.local.xcconfig`, which both apps read, from four secrets. The file is git-ignored and exists only on the runner. It checks the values the way the app does at launch, so a wrong secret fails here.
2. `upload`, or `upload ios`, for the iPhone app:
   - stops, naming the setting, if any secret below is missing, before it makes or fetches anything;
   - makes a temporary keychain with a random password and puts it first in the search list;
   - runs `fastlane match appstore --readonly true` (also `MATCH_READONLY=true`), which clones the match repo with the read token, decrypts it with `MATCH_PASSWORD`, and puts the Apple Distribution certificate and the `match AppStore dev.kylejs.pillar` profile into that keychain. Read-only, match never signs in to Apple and makes nothing; it stops if the repo lacks either one;
   - archives the Release build with manual signing: the distribution identity for every target, and the profile for the app target only, through a git-ignored `ios/Config/PillarSigning.local.xcconfig` it writes for the archive. The archive needs no development certificate and never talks to Apple;
   - checks that the archived app carries the four settings from `config`;
   - exports with manual signing and uploads with the API key. Xcode picks the next free build number, so nothing in the repo is bumped;
   - when it exits, passed or failed, deletes the keychain, puts the search list back, and deletes the key file and the signing xcconfig. A keychain it can't delete fails the run.
3. `upload mac`, for the Mac app ([0159](decisions/0159-the-mac-upload-sends-the-package-it-checked-with-a-build-number-from-the-clock.md)). The `upload-mac` job runs it ([the Mac section](#the-mac-app)):
   - needs the same settings, and stops, naming the setting, if one is missing;
   - stops if another Mac upload runs as the same user, on any checkout;
   - makes a temporary keychain of its own, as above;
   - runs the same read-only match with `--platform macos --additional_cert_types mac_installer_distribution`, for the Apple Distribution certificate, the Mac installer certificate and the `match AppStore dev.kylejs.pillar macos` profile. It stops, naming the one that is missing, before anything is built. match's output holds the certificates' owner, so the log gets only its errors;
   - archives `PillarMac` in Release with manual signing: the distribution identity for every target, and the profile for the app target only, through a git-ignored `ios/Config/PillarMacSigning.local.xcconfig`. The build number is the UTC date and time ([below](#build-numbers));
   - checks the archived app: it carries the four settings from `config`; `codesign --verify --deep --strict` passes; the Apple Distribution certificate signed it; it has the App Sandbox; and its entitlements are the ones in `ios/PillarMac/PillarMac.entitlements`, with the Keychain access group a sign-in is kept in ([0195](decisions/0195-the-mac-app-keeps-its-sign-in-in-the-data-protection-keychain.md)), plus the application and team identifiers the profile adds. An entitlement that differs is named, without its value, which holds the team;
   - checks the archived app's icon with `scripts/check-mac-icon`, since App Store Connect refuses a package without one only at the upload ([0160](decisions/0160-the-mac-apps-icon-is-an-asset-catalogue-set-made-from-the-iphones-by-a-script-with-every-size-in-its-icns.md));
   - exports the installer package to a file, with no key, and checks it: `pkgutil --check-signature` passes, the Mac installer certificate signed it, and the app in it passes the same signature and entitlement checks as the archived one;
   - uploads that file with `xcrun altool --upload-package` and the API key;
   - when it exits, passed, failed or stopped by a signal, does the same cleanup, and also deletes the archive, the package and the profile match installed. A profile that was there before the run stays, and so does another session's keychain in the search list.
4. `cleanup`, or `cleanup mac`, deletes what an upload that was killed left behind. The workflow doesn't need it, as the runner is thrown away after each job. `cleanup mac` refuses to run during a Mac upload, and `upload mac` does the same cleanup before it starts.

Nothing the workflow runs creates, renews or revokes a certificate or profile. Only the owner's lanes below do, on his Mac.

### Build numbers

- **iPhone:** Xcode asks App Store Connect for the next free number as it uploads (`manageAppVersionAndBuildNumber`).
- **Mac:** the script sets the UTC date and time, such as `20261228.1910` for 19:10 and `20261228.7` for 00:07. Xcode picks a number only when it uploads by itself, and Apple asks that a Mac app's build numbers go up across every version, which these do.

App Store Connect keeps each platform's builds apart, so the two never meet: both apps can have the same version, and the Mac's numbers don't move the iPhone's.

## The API key's role

The key only uploads the build, so it needs no more than the least role that can upload one. Apple's [Roles and access](https://developer.apple.com/support/roles/) page, row "Upload builds", gives it to Account Holder and Admin in full, and to **App Manager** and **Developer** with "access to Certificates, Identifiers & Profiles, granted in Users and Access". Developer is the least of those. The Admin role is no longer needed in CI: nothing in it makes a certificate or cloud-signs.

To be confirmed on the first run: the page describes users, and doesn't say whether a team API key with the Developer role uploads without that extra access, or how a key gets it. If the upload is refused for the key's permissions, make the key App Manager instead. Don't go back to Admin.

## Secrets

All eleven are secrets of the `testflight` environment, not repository secrets. The environment is limited to main, so no workflow on another branch can read them.

| Secret | What it is, and where its value comes from |
|---|---|
| `APP_STORE_CONNECT_KEY_ID` | The API key's ID. App Store Connect, Users and Access, Integrations, App Store Connect API, Team Keys. |
| `APP_STORE_CONNECT_ISSUER_ID` | The Issuer ID shown above that list. |
| `APP_STORE_CONNECT_KEY` | The whole `AuthKey_<Key ID>.p8` file the key came with, BEGIN and END lines included. Its role: see above. A key made for this repo alone can be revoked without touching the mac studio's. |
| `APPLE_TEAM_ID` | The team the app is signed for. Apple Developer, Account, Membership details. |
| `MATCH_GIT_URL` | The private match repo's `https://` URL, with no user or token in it. |
| `MATCH_GIT_TOKEN` | A fine-grained personal access token that can read the match repo and nothing else (step 3). The script sends it to git as a header. |
| `MATCH_PASSWORD` | The passphrase the match repo's files are encrypted with, chosen the first time `create_signing` runs. |
| `PILLAR_GOOGLE_IOS_CLIENT_ID` | The iOS OAuth client's ID, from Google Cloud's Credentials page. The same value as in a local `Pillar.local.xcconfig`. |
| `PILLAR_GOOGLE_URL_SCHEME` | That ID reversed, as Google's console shows it. |
| `PILLAR_GOOGLE_SERVER_CLIENT_ID` | The web client's ID, the service's `PILLAR_GOOGLE_CLIENT_ID`. |
| `PILLAR_SERVICE_BASE_URL` | The mail service's URL on the tailnet, written plainly with `https://`. The script escapes it for the xcconfig. |

## The owner's lanes

Three lanes for the iPhone app in `ios/fastlane/Fastfile` (the Mac app's two are in [the Mac section](#the-mac-app)), run from `ios/` on the owner's Mac with the pinned Ruby and gems (`mise install` and `bundle install` once, in the repo; see `AGENTS.md`). Each needs the match repo's URL in the environment, and the two that write also need the team. Set them in a subshell, so they never reach a shell that later signs another app:

```
(
  cd ios
  export MATCH_GIT_URL=<the match repo's URL> FASTLANE_TEAM_ID=<the APPLE_TEAM_ID secret's value>
  bundle exec fastlane <lane>
)
```

`create_signing` and `renew_signing` make certificates and profiles in the Apple account, so they refuse to run on CI (`CI` or `GITHUB_ACTIONS` set), and refuse to run without `FASTLANE_TEAM_ID`. They sign in with your Apple ID, not an API key.

### Keeping it apart from other apps' signing

- **Its own match repo and passphrase.** Never point `MATCH_GIT_URL` at another app's match repo, and never reuse its passphrase. match keeps a passphrase in the login keychain under the repo's URL, so two repos' passphrases don't overwrite each other.
- **Its own team, named.** `FASTLANE_TEAM_ID` makes match work in Pillar's team even when the Apple ID belongs to others.
- **Nothing exported for good.** `MATCH_GIT_URL`, `MATCH_PASSWORD` and `FASTLANE_TEAM_ID` go in a subshell, as above, never in a shell profile. fastlane prefers these variables to a Matchfile's own values, so one left exported would send another app's match, even one whose Matchfile names its repo, to this repo, with this passphrase and team.
- **Its own Ruby and gems.** `.tool-versions` and `vendor/bundle` belong to this checkout; nothing is installed for every project.
- **Its own certificate.** `create_signing` makes one Apple Distribution certificate in Pillar's team. Apple allows only a few per team, so if that team also signs other apps through match, use their match repo's certificate instead of making a second one. Xcode's automatic signing and cloud-managed certificates are separate and untouched.

### `create_signing`: once, to set signing up

```
bundle exec fastlane create_signing
```

- **Asks for:** your Apple ID (or set `FASTLANE_USER`), its password and the two-factor code; the team comes from `FASTLANE_TEAM_ID`; a new passphrase for the match repo the first time (or set `MATCH_PASSWORD`), which match offers to keep in the login keychain; and git's credentials for the match repo, if git doesn't have them.
- **Writes:** in the Apple account, an Apple Distribution certificate and an App Store profile for `dev.kylejs.pillar`, named `match AppStore dev.kylejs.pillar`, each only if the match repo doesn't already hold a valid one; in the match repo, the certificate, its private key and the profile, encrypted with the passphrase, as a commit pushed to its default branch; on the Mac, the certificate and key in the login keychain and the profile installed for Xcode.

### `renew_signing`: once a year, when the expiry check fails

```
bundle exec fastlane renew_signing
```

Add `days:60` to renew a certificate that expires within 60 days instead of the default 30.

- **Asks for:** the same as `create_signing`. The passphrase is the one the repo already uses.
- **Writes:** if the certificate expires within the window, a new Apple Distribution certificate in the Apple account, and the old one removed from the match repo. The old one isn't revoked: it stops working on its own date, and can be revoked in Certificates, Identifiers & Profiles if the account runs out of distribution certificates. On every run, a new App Store profile in the Apple account that names the current certificate, replacing the old profile. Both are pushed to the match repo as a commit and installed on the Mac.

**When the certificate is being replaced, delete the old profile first.** In Certificates, Identifiers & Profiles, delete `match AppStore dev.kylejs.pillar` (the iPhone's, not the Mac's `... macos`). The old profile names the old certificate, so the lane can't find it to replace it, and Apple takes no second profile with the same name. The lane replaces a profile that names the current certificate and never deletes one that names another, and it won't make one under another name: `scripts/testflight` selects only `match AppStore dev.kylejs.pillar`, so a name with a timestamp after it would stop uploads at the archive. When the profile is still there, the lane stops with an error that begins "Apple already holds a profile named" and names what to delete. Where things stand then:

- The new certificate is already in the Apple account and pushed to the match repo, with the old one removed: match pushes it before it makes the profile.
- The match repo still holds the old profile, which names the old certificate, so iPhone uploads from CI fail at the archive until the lane has run again.
- The old profile is still in the Apple account. The old certificate is too, as it isn't revoked.

Delete the profile and run `renew_signing` again, with the same `days:` if you passed one. It keeps the new certificate, makes the profile and pushes it, and uploads work again. The Apple account loses nothing in a stop.

When the certificate isn't being replaced (a profile that expires first, or a capability added to the app ID, as in [Push Notifications](#push-notifications-on-the-app-id)), there is nothing to delete first: the lane finds the profile, deletes it and makes it again in the same run.

### `check_signing_expiry`: whenever you like, or monthly

```
bundle exec fastlane check_signing_expiry
```

Add `days:60` for a wider window. It runs on CI as well, given `MATCH_GIT_URL`, `MATCH_GIT_BASIC_AUTHORIZATION` and `MATCH_PASSWORD`.

- **Asks for:** the passphrase, if `MATCH_PASSWORD` isn't set and the login keychain doesn't hold it, and git's credentials for the match repo.
- **Writes:** nothing. It clones the match repo into a temporary folder, decrypts it there, prints each certificate and profile, the Mac app's included, with its expiry date and the days left, and deletes the folder. It fails when any of them expires within the window, and names the lanes to run: `renew_signing` for the Apple Distribution certificate and the iPhone items, `renew_mac_signing` for the Mac items. `ios/fastlane/test/signing_test.rb` tests the dates it reads and what counts as expiring.

## Setting it up

Once, in this order. The `testflight` environment already exists, limited to main, from the first setup under 0029.

1. Install the pinned Ruby and gems on your Mac, from the repo's root:

   ```
   mise install
   bundle config set --local path vendor/bundle
   bundle install
   ```

2. Create the private match repo, empty, under an account or organization of yours. Its name and URL go only in `MATCH_GIT_URL`, never in this repo. Then run `create_signing` as above.

3. Make the read token for CI: a fine-grained personal access token whose repository access is only the match repo, with Contents set to Read-only (GitHub adds Metadata read-only itself) and nothing else. Give it an expiry you will see coming, and note the date: CI stops fetching signing when it lapses.

4. Make the App Store Connect key with the least role (above): App Store Connect, Users and Access, Integrations, Team Keys, with the Developer role. Then set the secrets. Each `gh secret set` asks for its value, except the key, which comes from its file:

   ```
   gh secret set MATCH_GIT_URL --env testflight --repo ky1ejs/pillar
   ```

   ```
   gh secret set MATCH_GIT_TOKEN --env testflight --repo ky1ejs/pillar
   ```

   ```
   gh secret set MATCH_PASSWORD --env testflight --repo ky1ejs/pillar
   ```

   ```
   gh secret set APP_STORE_CONNECT_KEY --env testflight --repo ky1ejs/pillar < AuthKey_KEYID.p8
   ```

   ```
   gh secret set APP_STORE_CONNECT_KEY_ID --env testflight --repo ky1ejs/pillar
   ```

   `APP_STORE_CONNECT_ISSUER_ID`, `APPLE_TEAM_ID` and the four `PILLAR_*` secrets stay as they are.

5. Nothing to do: the workflow already installs the pinned Ruby and gems with `ruby/setup-ruby` and gives the upload step the three match secrets.

6. Clear out what the old signing left. No secret becomes unused: every one the workflow read before, it still reads, and step 4 replaced the key's two. Revoke the old key in App Store Connect if it was made only for this workflow, and revoke any development certificate named "Created via API" that an earlier run left in Certificates, Identifiers & Profiles.

7. Turn uploads back on:

   ```
   gh variable set TESTFLIGHT_READY --body true --repo ky1ejs/pillar
   ```

8. Run the workflow by hand once and check that the build reaches TestFlight:

   ```
   gh workflow run testflight.yml --ref main --repo ky1ejs/pillar
   ```

If the `testflight` environment ever has to be made again, create and limit it before adding any secret, as a workflow that names a missing environment creates it open to every branch:

```
gh api -X PUT repos/ky1ejs/pillar/environments/testflight --input - <<<'{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
```

```
gh api -X POST repos/ky1ejs/pillar/environments/testflight/deployment-branch-policies -f name=main -f type=branch
```

The app's App Store Connect record and its internal TestFlight group, which gets every build, came from `app-store new-app dev.kylejs.pillar` on the mac studio.

## The Mac app

Decision [0127](decisions/0127-mac-builds-reach-kyle-through-testflight-with-the-iphone-apps-bundle-id.md) sends Mac builds through TestFlight with the iPhone app's bundle ID, `dev.kylejs.pillar`, and the same App Store Connect record. The workflow's `upload-mac` job runs `scripts/testflight upload mac` ([What it does](#what-it-does)) with every release. It has no switch of its own ([0193](decisions/0193-mac-uploads-have-no-switch-of-their-own-and-make-no-deployment.md)).

**To stop Mac uploads** if they go wrong, merge a pull request that removes the `upload-mac` job from `.github/workflows/testflight.yml`. The iPhone's uploads go on. `TESTFLIGHT_READY` set to `false` stops both.

The job runs on GitHub's `xcode-27` runner, which is thrown away after each job, so a cancelled upload leaves nothing behind. Never move it to the Mac Studio before PILLAR-377 has merged, which cleans up after a cancelled upload there.

### Installing a build on a Mac

The Mac needs Apple silicon and macOS 27 or later.

1. Install [TestFlight](https://apps.apple.com/us/app/testflight/id899247664) from the Mac App Store, and open it signed in with the Apple Account that is the internal group's tester.
2. Choose Pillar and click Install. TestFlight can also install later builds by itself.

The TestFlight build is signed with the team, so it has the Keychain access group and can keep a sign-in ([0195](decisions/0195-the-mac-app-keeps-its-sign-in-in-the-data-protection-keychain.md)). A build made by hand needs the team too: `docs/mac-sign-in.md` says how.

The Mac builds should reach the internal group with nothing to do on the website. Apple says that [automatic distribution](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/), which the group has, delivers builds to all its members, but doesn't say that it covers a second platform, so check it on the first build. If the build is in App Store Connect under TestFlight, macOS, and not in the group, open the group, click the add button (+) next to Builds and choose it.

### What the Mac app signs with

| Item | Where it comes from |
|---|---|
| Apple Distribution certificate | The iPhone app's, already in the match repo. A Mac App Store profile accepts it, so the Mac lanes reuse it and never make, replace or revoke one. If the match repo has none, the Mac lanes stop and say to run `create_signing` first. |
| Mac installer certificate | New: "Mac Installer Distribution", which signs the package a Mac App Store upload needs. In the match repo's `certs/mac_installer_distribution/`. |
| Mac App Store profile | New: `match AppStore dev.kylejs.pillar macos`, in `profiles/appstore/` as `AppStore_dev.kylejs.pillar.provisionprofile`. The iPhone profile is a `.mobileprovision` with another name, so neither replaces the other. |

Apple limits each kind of certificate per team, so the Mac installer certificate counts toward its own limit. If a lane hits it, it fails and says to revoke an old one in Certificates, Identifiers & Profiles. Never run `fastlane match nuke` to clear it: that revokes the iPhone app's certificate too.

### The Mac lanes

Run from `ios/` on the owner's Mac, with the same `MATCH_GIT_URL` and `FASTLANE_TEAM_ID` and the same subshell as for the iPhone lanes above. `MATCH_PASSWORD` is needed only if the login keychain doesn't hold the passphrase. They refuse to run on CI. They sign in with your Apple ID.

```
bundle exec fastlane create_mac_signing
```

Once. Checks that the match repo holds a valid Apple Distribution certificate, then makes the Mac installer certificate and the Mac App Store profile if the repo doesn't already hold them, and pushes only those (with the certificate's key) to the match repo. The iPhone files stay as they are.

```
bundle exec fastlane renew_mac_signing
```

When `check_signing_expiry` fails on a Mac item. Add `days:60` for a wider window. It stops, pushing nothing, if the Apple Distribution certificate expires within the window: run `renew_signing` first, which replaces it for both apps, then this lane. Otherwise it replaces the Mac installer certificate if that expires within the window (the old one is removed from the match repo, not revoked), and always makes a new Mac App Store profile that names the current Apple Distribution certificate.

After `renew_signing` has made a new Apple Distribution certificate, first delete the old Mac profile, `match AppStore dev.kylejs.pillar macos`, in Certificates, Identifiers & Profiles (never the iPhone's, which has no `macos`). Apple takes no second profile with that name and the lane never deletes one, so while the old profile is there the lane stops with a message that says so, having pushed at most a new installer certificate. Delete the profile and run the lane again. [What renews when](#what-renews-when) has the whole yearly order for both apps.

`check_signing_expiry` also lists the Mac installer certificate and the Mac profile.

### Setting it up

In this order, as decision PILLAR-D114 asks of Kyle:

1. In App Store Connect, open the Pillar app (`dev.kylejs.pillar`) and add the macOS platform to it, so the same record takes Mac builds.
2. On your Mac, with the iPhone app's `create_signing` already run, from `ios/` with `MATCH_GIT_URL` and `FASTLANE_TEAM_ID` exported in a subshell (and `MATCH_PASSWORD` only if the login keychain doesn't hold the passphrase), run `bundle exec fastlane create_mac_signing`.
3. Check that the `upload-mac` job of the next release is green. To start one at once, run the TestFlight workflow by hand on main from the Actions tab.

No new secret is needed. The Mac upload reads the ones the iPhone upload reads, from the `testflight` environment: `MATCH_GIT_URL`, `MATCH_GIT_TOKEN`, `MATCH_PASSWORD`, `APP_STORE_CONNECT_KEY`, `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APPLE_TEAM_ID` and the four `PILLAR_*` ones. The read token already reads the whole match repo, and the Mac files are encrypted with the same `MATCH_PASSWORD`.

### What renews when

- **Apple Distribution certificate:** once a year, with `renew_signing`, for both apps.
- **iPhone App Store profile:** with every `renew_signing`. It can't outlast the Apple Distribution certificate it names.
- **Mac installer certificate:** once a year, with `renew_mac_signing`, which replaces it only inside the window.
- **Mac App Store profile:** with every `renew_mac_signing`. It can't outlast the Apple Distribution certificate it names.

When `check_signing_expiry` fails, it names the lanes to run, with the same `days:` it ran with. Run them in this order. Step 1 applies only while a profile still names a replaced Apple Distribution certificate: this run is replacing it, or an earlier one did and stopped at a profile. Otherwise run only the lanes.

1. Only then: in Certificates, Identifiers & Profiles, delete the iPhone profile `match AppStore dev.kylejs.pillar`, and, if the Mac app is set up, the Mac profile `match AppStore dev.kylejs.pillar macos`. Both name the old certificate, and the lanes delete no profile that does. After a stop the check may not list the certificate, since the match repo already holds the new one, so go by the profiles it or the lane's message names.
2. `bundle exec fastlane renew_signing`, when the certificate or an iPhone item is listed. It stops, with a message that names the profile, if you skipped step 1. It has then already pushed the new certificate, so delete the profile and run it again with the same `days:`. Until it has finished, iPhone uploads fail at the archive: the match repo holds the new certificate and still the old iPhone profile.
3. `bundle exec fastlane renew_mac_signing`, when the certificate or a Mac item is listed, once `renew_signing` has finished. It stops at once, pushing nothing, while the Apple Distribution certificate still needs replacing. Until it has finished, Mac uploads fail at the archive, as the repo still holds the old Mac profile; if it stops at that profile, iPhone uploads already work, so delete the Mac profile and run it again.

Run `check_signing_expiry` again, with the same `days:`, to see it pass. It reads dates, not which certificate a profile names, so after a stop it can pass while uploads still fail: the renewal is done when each lane you needed has run to the end.

## Push Notifications on the app ID

The app has the Push Notifications capability (`aps-environment` in `ios/Pillar/Pillar.entitlements`) and the `remote-notification` background mode, so the service can send it silent pushes (FR-33). The App Store profile that signs the archive must carry the capability, or the archive step fails. A profile made before the capability was on the app ID doesn't. Once, before a build with this entitlement uploads:

1. In Certificates, Identifiers & Profiles, open the `dev.kylejs.pillar` App ID and tick Push Notifications.
2. Run `bundle exec fastlane renew_signing`, as in [the lane's section](#renew_signing-once-a-year-when-the-expiry-check-fails). It makes a new `match AppStore dev.kylejs.pillar` profile on every run, which now carries the capability, and pushes it to the match repo. `create_signing` keeps a profile the repo already holds, so it doesn't do this.

Until both are done, the upload fails at the archive. The service's APNs key (see `docs/service.md`) is a separate setting and needs nothing from this.

## Default mail app

iOS offers Pillar as the default mail app only once it is signed with `com.apple.developer.mail-client`, which Apple grants on request (decision [0120](decisions/0120-mailto-links-open-compose.md)). In this order, as an archive with the entitlement and a profile without it fails:

1. Signed in as the Account Holder, fill in Apple's [request form](https://developer.apple.com/contact/request/default-mail-client) for `dev.kylejs.pillar`, and wait for the grant.
2. In Certificates, Identifiers & Profiles, open the `dev.kylejs.pillar` App ID and turn on Default Mail App.
3. Run `bundle exec fastlane renew_signing`, as for Push Notifications above, and check that the new profile lists `com.apple.developer.mail-client`.
4. Add this to `ios/Pillar/Pillar.entitlements` and merge it:

   ```
   <key>com.apple.developer.mail-client</key>
   <true/>
   ```

5. On the iPhone, with that build installed, pick Pillar in Settings, Apps, Default Apps, Email.

## What only a real run shows

The `ui-tests` job installs and launches the Release build on a simulator with stand-in config (`scripts/check-ios-launch`, run by `scripts/test-ios --ui-and-launch`), so a framework the app doesn't embed, or a trap at launch on the config, fails the release run before an upload (PILLAR-81). No pull request runs it since [0168](decisions/0168-the-launch-check-runs-in-the-release-run-not-in-a-pull-request.md): a change that only breaks the Release build's start is found by the next release run on main and holds the upload until it is fixed or reverted. `scripts/test-ios` with no mode still runs it locally. It can't show what only a signed build on a phone does: signing, entitlements and the Keychain.

The tests stand in for match, Xcode and the keychain, so these are unchecked until the first run:

- that `ruby/setup-ruby` installs the pinned Ruby on the `xcode-27` image;
- that match clones with the token as a header, and imports the identity into the temporary keychain without a prompt;
- that codesign finds the identity there, and that the frameworks and Swift packages sign with the distribution identity while only the app target takes the profile;
- that the export signs manually and uploads with a Developer key. `-allowProvisioningUpdates` is on the export so xcodebuild uses the key for the upload; with manual signing it can at most download a profile. If the export is refused because the key can't download profiles, try it without that flag before raising the key's role.

For the Mac app, the first run of the workflow's `upload-mac` job is the first with real certificates, a real profile and a real upload, so these are unchecked until then:

- that match brings both certificates and the profile into the temporary keychain and Xcode's folder, and that the certificates' names start as the script expects: `Apple Distribution: ` and `3rd Party Mac Developer Installer: `;
- that Xcode signs the archive and the package with them without a prompt, and picks the installer certificate from `Mac Installer Distribution`;
- which entitlements Xcode adds from a real profile. If it adds one the script doesn't expect, the run stops before the upload and names it;
- that the profile allows the Keychain access group. Apple's profiles allow every group that starts with the team's ID, so the one made before the app had the group should. If it doesn't, the archive fails and says so, and `renew_mac_signing` makes another;
- that `pkgutil --check-signature` trusts the signed package;
- that `altool` uploads with the environment's key, and App Store Connect takes the package and its build number;
- that the app starts with the hardened runtime on ([0151](decisions/0151-the-mac-apps-tests-run-in-an-app-the-script-launches.md)).

## Running it locally

On a Mac with the pinned Ruby and gems installed and the same variables set: `scripts/testflight config`, then `upload` or `upload mac`. Their files go in `ios/build/pillar-testflight` and `ios/build/pillar-testflight-mac`. `config` won't replace an existing `Pillar.local.xcconfig` outside CI. `upload` puts its keychain first in your search list while it runs and puts the list back when it exits; match also installs the profile for Xcode, where the iPhone's stays and the Mac's is deleted unless it was there before. Run one at a time in a checkout, since each generates the Xcode project.
