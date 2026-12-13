# TestFlight

The TestFlight workflow (`.github/workflows/testflight.yml`) builds main on GitHub's macOS runner, signs it and uploads it to the app's internal TestFlight group. Decision [0029](decisions/0029-testflight-from-github-runner.md) says why it runs there and not on the mac studio.

## When it runs

- On a push to main that changes `ios/` or `.xcode-version`. A change to the scripts or the workflow alone waits for the next app change, the monthly run or a run by hand.
- At 09:23 UTC on the 1st of each month, so TestFlight always holds a build younger than its 90-day limit. GitHub turns this off after 60 days with no activity in the repo.
- By hand: Actions, TestFlight, Run workflow, on main.

It never runs on a pull request, and it does nothing until the repository variable `TESTFLIGHT_READY` is `true` (step 5 below). One upload runs at a time, and a push that lands during an upload waits for it.

Swift packages resolve from `ios/project.yml`'s exact pins, but their own dependencies float within their manifests' ranges until a `Package.resolved` is committed (PILLAR-31), so two uploads of the same commit can differ there.

## What it does

`scripts/testflight` does each step, and `scripts/test-testflight` tests them against stand-ins for Xcode and Apple's API.

1. `config` writes `ios/Config/Pillar.local.xcconfig` from four secrets. The file is git-ignored and exists only on the runner. It checks the values the way the app does at launch, so a wrong secret fails here.
2. `upload` generates the project, archives the Release build with Xcode's automatic signing and the API key, checks that the archived app carries the four settings, then signs it for the App Store with the cloud-managed distribution certificate and uploads it. Xcode picks the next free build number, so nothing in the repo is bumped.
3. `cleanup` runs even when the upload failed. The archive signs for development first, and a fresh runner has no development certificate, so Xcode makes one through the key on every run. An account holds only so many, so `cleanup` revokes the development certificates that weren't in the runner's keychain before the archive. It revokes nothing else, and nothing at all off GitHub Actions. If the keychain can't be read before the archive, nothing is built.

## Secrets

All eight are secrets of the `testflight` environment, not repository secrets. The environment is limited to main, so no workflow on another branch can read them.

| Secret | What it is, and where its value comes from |
|---|---|
| `APP_STORE_CONNECT_KEY_ID` | The API key's ID. App Store Connect, Users and Access, Integrations, App Store Connect API, Team Keys. |
| `APP_STORE_CONNECT_ISSUER_ID` | The Issuer ID shown above that list. |
| `APP_STORE_CONNECT_KEY` | The whole `AuthKey_<Key ID>.p8` file the key came with, BEGIN and END lines included. The key needs the Admin role: Apple lets no lesser key make certificates or cloud-sign. A key made for this repo alone can be revoked without touching the mac studio's. |
| `APPLE_TEAM_ID` | The team the app is signed for. Apple Developer, Account, Membership details. |
| `PILLAR_GOOGLE_IOS_CLIENT_ID` | The iOS OAuth client's ID, from Google Cloud's Credentials page. The same value as in a local `Pillar.local.xcconfig`. |
| `PILLAR_GOOGLE_URL_SCHEME` | That ID reversed, as Google's console shows it. |
| `PILLAR_GOOGLE_SERVER_CLIENT_ID` | The web client's ID, the service's `PILLAR_GOOGLE_CLIENT_ID`. |
| `PILLAR_SERVICE_BASE_URL` | The mail service's URL on the tailnet, written plainly with `https://`. The script escapes it for the xcconfig. |

## Setting it up

Once, in this order.

1. The app needs an App Store Connect record and an internal TestFlight group that gets every build. Apple's API can't make the record; `app-store new-app dev.kylejs.pillar` on the mac studio does the rest and prints the website's steps for the record.
2. Development signing needs at least one registered device on the account.
3. Create the `testflight` environment, limited to main, before adding any secret to it. A workflow that names a missing environment creates it open to every branch.

   ```
   gh api -X PUT repos/ky1ejs/pillar/environments/testflight --input - <<<'{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
   ```

   ```
   gh api -X POST repos/ky1ejs/pillar/environments/testflight/deployment-branch-policies -f name=main -f type=branch
   ```

4. Add the secrets. Each `gh secret set` asks for its value, except the key, which comes from its file.

   ```
   gh secret set APP_STORE_CONNECT_KEY --env testflight --repo ky1ejs/pillar < AuthKey_KEYID.p8
   ```

   Then the other seven, one at a time, each pasted when asked:

   ```
   gh secret set APP_STORE_CONNECT_KEY_ID --env testflight --repo ky1ejs/pillar
   ```

   Repeat for `APP_STORE_CONNECT_ISSUER_ID`, `APPLE_TEAM_ID`, `PILLAR_GOOGLE_IOS_CLIENT_ID`, `PILLAR_GOOGLE_URL_SCHEME`, `PILLAR_GOOGLE_SERVER_CLIENT_ID` and `PILLAR_SERVICE_BASE_URL`.

5. Turn the workflow on. Until this variable is `true`, every run skips its job, so no run can create the environment open to every branch.

   ```
   gh variable set TESTFLIGHT_READY --body true --repo ky1ejs/pillar
   ```

6. Run the workflow by hand once and check that the build reaches TestFlight.

   ```
   gh workflow run testflight.yml --ref main --repo ky1ejs/pillar
   ```

## What only a real run shows

The tests stand in for Xcode, the keychain and Apple's API, so these are unchecked until the first run:

- that the hosted runner's keychain takes the development certificate Xcode makes without a prompt;
- that App Store Connect lists the new certificate under the serial the keychain shows;
- that the cloud-managed distribution certificate signs the export, as it does on the mac studio.

If a run fails after the archive, the cleanup step's log says whether the certificate was revoked. If it says one may remain, revoke it in Certificates, Identifiers & Profiles: it is named "Created via API".

## Running it locally

On a Mac with the same variables set, `scripts/testflight config`, then `upload`, then `cleanup`. Its files go in `ios/build/testflight`. `config` won't replace an existing `Pillar.local.xcconfig` outside CI. Off GitHub Actions `cleanup` only deletes the key file: Xcode makes no development certificate when the keychain already holds one, and on a Mac in use another certificate could appear during the archive.
