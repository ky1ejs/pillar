# TestFlight

The TestFlight workflow (`.github/workflows/testflight.yml`) builds main on GitHub's macOS runner, signs it with the certificate and profile kept in a private match repo, and uploads it to the app's internal TestFlight group. Decision [0029](decisions/0029-testflight-from-github-runner.md) says why it runs there and not on the mac studio, and [0031](decisions/0031-testflight-signs-with-match.md) why it signs with fastlane match.

## Uploads stay off until the setup below is done

The workflow does nothing while the repository variable `TESTFLIGHT_READY` isn't `true`. It was `true` before this signing change, and the change touches `ios/`, so its own merge starts an upload. Set it to `false` **before** the change merges, and keep it off until step 7 below, so main doesn't go red on a run that lacks the match secrets or the workflow change:

```
gh variable set TESTFLIGHT_READY --body false --repo ky1ejs/pillar
```

## When it runs

- On a push to main that changes `ios/` or `.xcode-version`. A change to the scripts or the workflow alone waits for the next app change, the monthly run or a run by hand.
- At 09:23 UTC on the 1st of each month, so TestFlight always holds a build younger than its 90-day limit. GitHub turns this off after 60 days with no activity in the repo.
- By hand: Actions, TestFlight, Run workflow, on main.

It never runs on a pull request. One upload runs at a time, and a push that lands during an upload waits for it.

Swift packages resolve from `ios/project.yml`'s exact pins, but their own dependencies float within their manifests' ranges until a `Package.resolved` is committed (PILLAR-31), so two uploads of the same commit can differ there.

## What it does

`scripts/testflight` does each step, and `scripts/test-testflight` tests them against stand-ins for match, Xcode and the keychain.

1. `config` writes `ios/Config/Pillar.local.xcconfig` from four secrets. The file is git-ignored and exists only on the runner. It checks the values the way the app does at launch, so a wrong secret fails here.
2. `upload`:
   - stops, naming the setting, if any secret below is missing, before it makes or fetches anything;
   - makes a temporary keychain with a random password and puts it first in the search list;
   - runs `fastlane match appstore --readonly true` (also `MATCH_READONLY=true`), which clones the match repo with the read token, decrypts it with `MATCH_PASSWORD`, and puts the Apple Distribution certificate and the `match AppStore dev.kylejs.pillar` profile into that keychain. Read-only, match never signs in to Apple and makes nothing; it stops if the repo lacks either one;
   - archives the Release build with manual signing: the distribution identity for every target, and the profile for the app target only, through a git-ignored `ios/Config/PillarSigning.local.xcconfig` it writes for the archive. The archive needs no development certificate and never talks to Apple;
   - checks that the archived app carries the four settings from `config`;
   - exports with manual signing and uploads with the API key. Xcode picks the next free build number, so nothing in the repo is bumped;
   - when it exits, passed or failed, deletes the keychain, puts the search list back, and deletes the key file and the signing xcconfig. A keychain it can't delete fails the run.
3. `cleanup` deletes what an upload that was killed left behind. The workflow doesn't need it, as the runner is thrown away after each job.

Nothing the workflow runs creates, renews or revokes a certificate or profile. Only the owner's lanes below do, on his Mac.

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

Three lanes in `ios/fastlane/Fastfile`, run from `ios/` on the owner's Mac with the pinned Ruby and gems (`mise install` and `bundle install` once, in the repo; see `AGENTS.md`). Each needs the match repo's URL in the environment first:

```
cd ios
export MATCH_GIT_URL=<the match repo's URL>
```

`create_signing` and `renew_signing` make certificates and profiles in the Apple account, so they refuse to run on CI (`CI` or `GITHUB_ACTIONS` set). They sign in with your Apple ID, not an API key.

### `create_signing`: once, to set signing up

```
bundle exec fastlane create_signing
```

- **Asks for:** your Apple ID (or set `FASTLANE_USER`), its password and the two-factor code; the team, if the Apple ID is on more than one (or set `FASTLANE_TEAM_ID`); a new passphrase for the match repo the first time (or set `MATCH_PASSWORD`), which match offers to keep in the login keychain; and git's credentials for the match repo, if git doesn't have them.
- **Writes:** in the Apple account, an Apple Distribution certificate and an App Store profile for `dev.kylejs.pillar`, named `match AppStore dev.kylejs.pillar`, each only if the match repo doesn't already hold a valid one; in the match repo, the certificate, its private key and the profile, encrypted with the passphrase, as a commit pushed to its default branch; on the Mac, the certificate and key in the login keychain and the profile installed for Xcode.

### `renew_signing`: once a year, when the expiry check fails

```
bundle exec fastlane renew_signing
```

Add `days:60` to renew a certificate that expires within 60 days instead of the default 30.

- **Asks for:** the same as `create_signing`. The passphrase is the one the repo already uses.
- **Writes:** if the certificate expires within the window, a new Apple Distribution certificate in the Apple account, and the old one removed from the match repo. The old one isn't revoked: it stops working on its own date, and can be revoked in Certificates, Identifiers & Profiles if the account runs out of distribution certificates. On every run, a new App Store profile in the Apple account that names the current certificate, replacing the old profile. Both are pushed to the match repo as a commit and installed on the Mac.

### `check_signing_expiry`: whenever you like, or monthly

```
bundle exec fastlane check_signing_expiry
```

Add `days:60` for a wider window. It runs on CI as well, given `MATCH_GIT_URL`, `MATCH_GIT_BASIC_AUTHORIZATION` and `MATCH_PASSWORD`.

- **Asks for:** the passphrase, if `MATCH_PASSWORD` isn't set and the login keychain doesn't hold it, and git's credentials for the match repo.
- **Writes:** nothing. It clones the match repo into a temporary folder, decrypts it there, prints each certificate and profile with its expiry date and the days left, and deletes the folder. It fails when any of them expires within the window, and says to run `renew_signing`. `ios/fastlane/test/signing_test.rb` tests the dates it reads and what counts as expiring.

## Setting it up

Once, in this order. The `testflight` environment already exists, limited to main, from the first setup under 0029.

1. Install the pinned Ruby and gems on your Mac, from the repo's root:

   ```
   mise install
   bundle config set --local path vendor/bundle
   bundle install
   ```

2. Create the private match repo, empty, under an account or organization of yours. Its name and URL go only in `MATCH_GIT_URL`, never in this repo. Then run `create_signing` as above, with `MATCH_GIT_URL` exported.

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

5. Apply this change to `.github/workflows/testflight.yml` and merge it. It adds a step that installs the pinned Ruby and gems, gives the upload step the three match secrets, and removes the step that revoked each run's development certificate, which no run makes any more. Save it as `testflight.patch` at the repo's root and run `git apply testflight.patch`. `ruby/setup-ruby` is pinned to the commit its v1.347.0 tag points to.

   ```diff
   --- a/.github/workflows/testflight.yml
   +++ b/.github/workflows/testflight.yml
   @@ -1,6 +1,6 @@
    name: TestFlight
    
   -# Builds the app from main, signs it and uploads it to TestFlight, on GitHub's macOS runner (decision 0029).
   +# Builds the app from main, signs it and uploads it to TestFlight, on GitHub's macOS runner (decisions 0029, 0031).
    # It runs on a push to main that changes the app, once a month so TestFlight always holds a build younger than
    # its 90-day limit, and by hand from the Actions tab. Never on a pull request: a pull request's code must not
    # reach the signing key. docs/testflight.md lists the secrets and the one-time setup.
   @@ -47,6 +47,10 @@
            run: |
              sudo xcode-select -s "/Applications/Xcode_$(cat .xcode-version).app"
              xcodebuild -version
   +      # The Ruby in .tool-versions, and the gems in Gemfile.lock (fastlane, for match), installed and cached.
   +      - uses: ruby/setup-ruby@dded702b094698505298fa97dd589e6cd7f0db38 # v1.347.0
   +        with:
   +          bundler-cache: true
          - name: Write the app's settings
            env:
              PILLAR_GOOGLE_IOS_CLIENT_ID: ${{ secrets.PILLAR_GOOGLE_IOS_CLIENT_ID }}
   @@ -60,10 +64,7 @@
              APP_STORE_CONNECT_ISSUER_ID: ${{ secrets.APP_STORE_CONNECT_ISSUER_ID }}
              APP_STORE_CONNECT_KEY: ${{ secrets.APP_STORE_CONNECT_KEY }}
              APPLE_TEAM_ID: ${{ secrets.APPLE_TEAM_ID }}
   +          MATCH_GIT_URL: ${{ secrets.MATCH_GIT_URL }}
   +          MATCH_GIT_TOKEN: ${{ secrets.MATCH_GIT_TOKEN }}
   +          MATCH_PASSWORD: ${{ secrets.MATCH_PASSWORD }}
            run: scripts/testflight upload
   -      - name: Revoke this run's development certificate
   -        if: always()
   -        env:
   -          APP_STORE_CONNECT_KEY_ID: ${{ secrets.APP_STORE_CONNECT_KEY_ID }}
   -          APP_STORE_CONNECT_ISSUER_ID: ${{ secrets.APP_STORE_CONNECT_ISSUER_ID }}
   -        run: scripts/testflight cleanup
   ```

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

## What only a real run shows

The tests stand in for match, Xcode and the keychain, so these are unchecked until the first run:

- that `ruby/setup-ruby` installs the pinned Ruby on the `xcode-27` image;
- that match clones with the token as a header, and imports the identity into the temporary keychain without a prompt;
- that codesign finds the identity there, and that the frameworks and Swift packages sign with the distribution identity while only the app target takes the profile;
- that the export signs manually and uploads with a Developer key. `-allowProvisioningUpdates` is on the export so xcodebuild uses the key for the upload; with manual signing it can at most download a profile. If the export is refused because the key can't download profiles, try it without that flag before raising the key's role.

## Running it locally

On a Mac with the pinned Ruby and gems installed and the same variables set: `scripts/testflight config`, then `upload`. Its files go in `ios/build/testflight`. `config` won't replace an existing `Pillar.local.xcconfig` outside CI. `upload` puts its keychain first in your search list while it runs and puts the list back when it exits; match also installs the profile for Xcode, where it stays.
