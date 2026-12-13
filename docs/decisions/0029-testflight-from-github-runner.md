# 0029. TestFlight builds upload from GitHub's macOS runner, not the mac studio

- **Date:** 2026-12-13
- **Source:** Kyle's question and answer in an agent session on 2026-12-13: "why are we using the mac studio on pillar when we could be using GH's macs for free?", then "Yes" to a pull request for a TestFlight workflow on GitHub's macOS runner, with Kyle adding the secrets in GitHub; FOUNDING.md, follow-up B and NFR-13; 0005
- **Changes:** FOUNDING.md follow-up B's last bullet, "After a merge, the loop uploads a build of main to the internal TestFlight group with `app-store` on the mac studio", and NFR-14's reason for automatic signing. Both are left as written.

**Context.** Follow-up B had the loop upload each merge of main to TestFlight with the mac studio's `app-store` tool. NFR-13 wants a scheduled rebuild before TestFlight's 90-day limit, and suggested the mac studio for it. Under 0005 the repo's CI already runs on GitHub's macOS runner, which is free for a public repo. An upload from the mac studio depends on the loop remembering to run it, and on that Mac being up and signed in.

**Choice.** The TestFlight workflow (`.github/workflows/testflight.yml`) builds main on GitHub's `xcode-27` macOS runner, signs it and uploads it to the internal TestFlight group. It runs on each push to main that changes the app (`ios/` or `.xcode-version`), on the 1st of each month, and by hand. It never runs on a pull request, and its job is skipped until the repository variable `TESTFLIGHT_READY` is true, which the owner sets once the `testflight` environment is limited to main. `scripts/testflight` does the work, so the steps can be tested off the runner (`scripts/test-testflight`).

- **Signing** is the mac studio's `app-store` approach, unchanged: Xcode's automatic signing with an App Store Connect API key with the Admin role, a cloud-managed distribution certificate, and the build number Xcode picks (`manageAppVersionAndBuildNumber`).
- **Secrets** live in a `testflight` environment limited to main: the API key, its IDs, the team ID, and the four settings `ios/Config/Pillar.xcconfig` leaves empty. The workflow writes them into the git-ignored `Pillar.local.xcconfig`, so the public repo never holds them. docs/testflight.md lists them.
- **Each run's development certificate is revoked.** A fresh runner has no development certificate, so each archive makes one through the key, and an account holds only so many. The workflow's last step revokes the development certificates that weren't in the keychain before the archive, even when the upload failed. It revokes only on GitHub Actions.
- **The mac studio no longer uploads after a merge.** `app-store` there stays for ad hoc builds and for a hand upload.

**Reason.** Kyle: "why are we using the mac studio on pillar when we could be using GH's macs for free?" A workflow uploads every app change without anyone running it, the schedule covers NFR-13 with no Mac involved, and the job runs where the app's CI already runs.

**What it costs.** The App Store Connect key, with the Admin role, is a secret of a public repo's environment. Only workflows on main can read it, and only admins can push to main (docs/approvals.md). A merge that changes only the service, docs or CI sends no new build, where follow-up B sent one on every merge; 0007's "a merge to main ... sends a TestFlight build" now holds for merges that change the app. GitHub turns off a public repo's scheduled workflows after 60 days with no activity in the repo, so a repo left idle that long also loses the monthly build.

**Reopen if.** (proposed) GitHub starts charging for macOS runners on public repos, Apple lets a lesser key cloud-sign, the app needs a build the hosted runner can't make, or a leaked key would reach more than this app.
