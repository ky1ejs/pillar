# 0031. TestFlight builds sign with fastlane match, not cloud signing with an Admin key

- **Date:** 2026-12-13
- **Source:** Kyle's choice in an agent session on 2026-12-13, after the upload on main failed: "I don't mind running match and logging in to do the certs etc, as long its handled for me". His choice covers adding Ruby, Bundler and fastlane, and changing the TestFlight workflow. Task PILLAR-71.
- **Supersedes:** [0029](0029-testflight-from-github-runner.md)'s **Signing** bullet and its **Each run's development certificate is revoked** bullet. The rest of 0029 (the runner, when it runs, the `testflight` environment, the four app settings) stands.

**Context.** Under 0029 the workflow signed with Xcode's automatic signing and a cloud-managed distribution certificate. Apple allows that only for an App Store Connect key with the Admin role, so an Admin key would sit in a public repo's `testflight` environment, and a leak would reach the whole Apple account. On 2026-12-13 the upload on main failed at export with `exportArchive Cloud signing permission error` (run 49102247347, attempt 3), because the key in the environment wasn't Admin. The archive also made a development certificate on every run, which the workflow then had to revoke through the API.

**Choice.** The app signs the way the Cut repo does, with fastlane match.

- **A private match repo** holds the Apple Distribution certificate, its key and the App Store profile for `dev.kylejs.pillar`, encrypted with `MATCH_PASSWORD`. Its URL, a token that can only read it, and the passphrase are secrets of the `testflight` environment; this public repo names none of them.
- **CI only reads.** `scripts/testflight upload` runs `fastlane match appstore --readonly true` into a temporary keychain it deletes on exit, archives with manual distribution signing (no development certificate), and exports and uploads with manual signing. Nothing CI runs creates, renews or revokes a certificate or profile, and the revoke step is gone.
- **The owner writes.** Three lanes in `ios/fastlane/Fastfile`, run from his Mac signed in with his Apple ID: `create_signing` the first time, `renew_signing` when the certificate is about to expire, and `check_signing_expiry`, which fails 30 days ahead. The two that write refuse to run on CI.
- **The API key** only uploads, so it takes the least role Apple's [Roles and access](https://developer.apple.com/support/roles/) page gives "Upload builds" (docs/testflight.md says which, and what is still to confirm), not Admin.
- **The project keeps automatic signing** (FOUNDING.md NFR-14), so Xcode and the mac studio's `app-store` tool work as before. Only the CI archive switches to manual signing, on its command line and in a git-ignored xcconfig it writes for that archive.
- **Uploads are off** (`TESTFLIGHT_READY` not `true`) from this change's merge until the owner finishes the setup in docs/testflight.md, which includes the workflow change the loop may not make.

**Reason.** Kyle: "I don't mind running match and logging in to do the certs etc, as long its handled for me". A key that can only upload, and a token that can only read one repo, reach far less than an Admin key if they leak. Cut already signs this way, so the pattern and its renewal routine are known.

**What it costs.** A renewal by hand once a year: the distribution certificate lasts a year, and when it lapses every upload fails until the owner runs `renew_signing`. The read token expires too, on the date he gives it. New dependencies: Ruby, Bundler and fastlane (0032, 0033), and a `ruby/setup-ruby` step in the workflow. A second private repo to keep. The workflow change needs the owner, since the loop may not edit a workflow that reads a secret.

**Reopen if.** (proposed) Apple lets a key with less than Admin cloud-sign, so the match repo and its renewal could go; the yearly renewal is missed often enough to break uploads; or fastlane match stops being maintained.
