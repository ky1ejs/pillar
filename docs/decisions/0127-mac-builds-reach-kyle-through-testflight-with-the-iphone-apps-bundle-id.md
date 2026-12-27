# 0127. Mac builds reach Kyle through TestFlight, on the iPhone app's bundle ID and App Store Connect record

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D111, option A, "TestFlight for Mac, same bundle ID and app record", on 2026-12-27; he wrote no words of his own. The signing and App Store Connect steps that are Kyle's are PILLAR-D114, still open when this was written. Extends [0029](0029-testflight-from-github-runner.md) and [0031](0031-testflight-signs-with-match.md).

**Context.** The iPhone app ships from a GitHub workflow that signs with fastlane match and uploads to TestFlight (0029, 0031). The `app-store` tool on the Mac Studio can't upload a Mac app, and Pillar doesn't use it. The `engineering` rules ask for an update channel before the first install, signing from the first release and the shipped artifact verified in the release job.

**Choice.** Kyle chose option A. Its consequence reads: "The Mac app is sandboxed and ships beside the iPhone build from the same workflow, with the secrets already in the `testflight` environment and the same monthly rebuild. No new dependency." The other options, a Developer ID build with Sparkle and no channel yet, were not chosen.

- **Channel:** TestFlight, the iPhone app's update channel. Bundle ID `dev.kylejs.pillar`, with the macOS platform added to Pillar's App Store Connect record. The OAuth client and the four config secrets are the same, and the service's one APNs topic covers both when M5 adds notifications.
- **What it needs from Kyle, once** (PILLAR-D111): add the macOS platform to Pillar's App Store Connect record, run the new Mac signing lane on his own Mac, and set the repository variable `TESTFLIGHT_MAC_READY` to `true`. PILLAR-D114 lists the signing steps. Also his, not the loop's: adding `test-mac` to main's required checks once it has run green (0128).
- **What verifies the artifact:** `scripts/testflight` (PILLAR-283) builds, signs and uploads the Mac app, and the workflow's `upload-mac` job fails unless each check passes (0128): `codesign --verify --deep --strict` on the archived app; the App Sandbox and network entitlements in its signature; the four config keys not empty; App Store Connect accepting the upload. `stapler` and `spctl` don't apply to a TestFlight build. It is done when a build has reached TestFlight that way. The signing lanes (PILLAR-282) include an expiry check on the Mac certificates and profile, and `docs/testflight.md` gains the Mac steps.
- **Sandbox:** TestFlight requires the App Sandbox; 0125 gives the entitlements.
- **Off until Kyle turns it on:** while `TESTFLIGHT_MAC_READY` isn't `true`, main stays green and nothing Mac is uploaded.

**Reason (the draft's, accepted by choosing it).** It reuses the signing, secrets, workflow and update channel Pillar already has, needs no new dependency, and keeps one bundle ID so sign-in and later notifications work on both apps unchanged.

**Reopen if.** Kyle wants the Mac app outside the store. A Developer ID build with a notarized disk image and Sparkle would need his yes for a new dependency, a Developer ID certificate, notarization credentials, an update key and somewhere to host the appcast (PILLAR-D111, option B). Or Apple's rules for Mac TestFlight builds stop what Pillar needs (proposed).
