# 0032. Dependency: fastlane

- **Date:** 2026-12-13
- **Source:** Kyle's choice in an agent session on 2026-12-13 to sign with match as Cut does (0031), which covers adding fastlane; task PILLAR-71; `Gemfile`, `Gemfile.lock`, `ios/fastlane/`

**Context.** TestFlight builds sign with a certificate and profile kept in a private match repo (0031). match is part of fastlane.

**Choice.** The `fastlane` gem is approved for the app's signing: CI runs only its `match` action, read-only (`scripts/testflight`), and the owner runs the lanes in `ios/fastlane/Fastfile`. It is pinned to an exact release in `Gemfile` (2.242.0), and `Gemfile.lock` pins every gem it brings with a SHA-256 checksum. Gems install into the checkout (`vendor/bundle`, git-ignored) and run through `bundle exec`, never globally. Dependabot proposes bumps weekly (its `bundler` entry).

**Reason.** match is the standard way to share one signing identity between a person's Mac and CI without cloud signing, and it handles certificates, keychains and profiles, where a mistake breaks every release. Kyle chose it, and the Cut repo already uses it. Writing the same by hand would be well over a few hundred lines of Apple API and keychain code.

**Alternative.** Xcode's cloud signing with an Admin key (0029), which this replaces. Signing by hand with a certificate exported into the `testflight` environment, which would leave its renewal and the profile to scripts of our own.

**License.** MIT (`gh api repos/fastlane/fastlane/license`, checked 2026-12-13). fastlane brings about a hundred other gems (`Gemfile.lock`); their licenses weren't checked one by one.

**Reopen if.** (proposed) fastlane stops being maintained, Apple's tools do what match does, or 0031 is reversed.
