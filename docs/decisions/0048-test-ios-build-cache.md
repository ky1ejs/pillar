# 0048. CI's `test-ios` job caches the Swift packages and the launch check's Release build

- **Date:** 2026-12-14
- **Source:** Kyle at the intake of goal PILLAR-64, 2026-12-13: "optimize iOS tests below 4 mins", with the constraint "The loop may edit the `test-ios` job in `.github/workflows/ci.yml` for this goal (caching and the like). No other workflow, and no other job in that file." Task PILLAR-66, PR #84.

**Context.** Every `test-ios` job started from nothing. It fetched the app's Swift packages (57 s in run 49220777005) and compiled them and the app for the tests (369 s from `test-ios: testing on` to the first test suite). Then `scripts/check-ios-launch` compiled everything again in Release (172 s). The job set no timeout, and one run hung for over an hour on 2026-12-13.

**Choice.** This record is Kyle's yes, quoted above, to these changes to the `test-ios` job in `ci.yml`, despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers nothing else in that file and no other workflow.

- **Steps.** An `actions/cache/restore` step runs before `Build and test`, and an `actions/cache/save` step after it (`actions/cache` v6.1.0, pinned by commit SHA).
- **What is cached:**
  - `ios/build/DerivedData`, without its `Logs` and `Index.noindex`: the packages' git clones and checkouts, and the build products, of `scripts/test-ios`. PR #84 first cached only `SourcePackages` from it; PILLAR-102 added the rest back (below).
  - `ios/build/LaunchCheck/DerivedData`: the folder `scripts/check-ios-launch` builds Release into, without its `Logs` and `Index.noindex`.
- **Key:** `test-ios-<OS>-xcode-<hash of .xcode-version>-<hash of ios/Package.resolved and ios/project.yml>`. The restore key is that key cut after the Xcode hash. A changed pin or project spec restores the newest cache for the same Xcode, then saves a new one. A new Xcode starts empty.
- **Save:** the save step runs only when no cache had the exact key. A run whose key is unchanged skips it.
- **Seeding:** a pull request's run can read only main's cache and its own. Main's push runs save the cache that every pull request reads. Until the first push to main after this merges, each pull request saves its own.
- **Size:** 903 MB as GitHub stores it. With the tests' build products as well, it was 1.12 GB. A new entry is saved only when the key changes, so main keeps about one at a time. GitHub evicts entries unused for 7 days, and the least recently used beyond the repo's 10 GB.
- **Timeout:** `timeout-minutes: 45` on the job. Runs took 11 to 33 minutes on 2026-12-13 and 14, with and without the cache.

Xcode's own build checks still decide what rebuilds. A cache that doesn't match the checkout costs time, never a wrong build. The app's own targets always recompile, since a fresh checkout gives their sources new modification times.

**The restored app bundle can't hide a missing embed.** The cache holds the launch check's built `Pillar.app`, `Frameworks/` folder included, and a changed `ios/project.yml` restores main's older one. Review 6328391742 on PR #84 asked whether a framework the new spec no longer embeds would stay in that bundle, so that `scripts/check-ios-launch` passes the PILLAR-81 break. It doesn't stay: Xcode's build database, in `Build/Intermediates.noindex/XCBuildData`, records every file a build wrote, and the next build deletes the ones no task writes any more. On 2026-12-14 (Xcode 27.1, iOS 27.1 simulator) `scripts/check-ios-launch` built the committed spec, the launch check's DerivedData went through `tar` and back as `actions/cache` stores it, every tracked file under `ios/` and `scripts/` was touched as a fresh checkout leaves it, and `embed: true` was removed from GRDB-dynamic. The next run printed:

```
note: Removed stale file '.../DerivedData/Build/Products/Release-iphonesimulator/Pillar.app/Frameworks/GRDB-dynamic.framework'
check-ios-launch: Pillar loads @rpath/GRDB-dynamic.framework/GRDB-dynamic, which the app doesn't embed.
check-ios-launch: error: the app would crash at launch: a framework it loads isn't in Pillar.app/Frameworks. [...]
```

and exited 1, with only `PillarStore.framework` and `PillarSync.framework` left in `Pillar.app/Frameworks`. A rebuild in place, with no `tar` round trip, did the same. So the built products stay in the cache, which saves rebuilding the bundle. This holds only while the build database is cached with the products: a change that caches `Build/Products` without `Build/Intermediates.noindex` must take the products out too.

**Why the tests' build products were left out, until PILLAR-102.** `scripts/test-ios` deleted `SourcePackages/workspace-state.json` before the tests, so that a `Package.resolved` missing a package fails the build. Without that file, Xcode checks every package out again from the cached clones. Nothing is fetched, but the checked-out files get new modification times, so every package compiles again.

PR #84 first cached the whole of `ios/build/DerivedData`. Its second and third runs restored that cache. Their logs had no `Fetching https://` line, but they had 14 `Checking out` lines and 168 `[GRDB] Compiling` lines, as many as the uncached first run.

The hosted runners' speed varied too much that night to compare raw times. Build-for-testing took 746 s and 772 s with that cache, and 433 s, 481 s and 857 s without it. Divided by each run's own unit and UI test time, as a measure of how fast that runner was, the build took 1.55 and 1.64 with the cache and 1.27 and 1.72 without. That was no measurable gain for 220 MB more to restore, so PR #84 left the tests' build products out until the packages stopped recompiling.

`scripts/check-ios-launch` keeps the state file. From the cache, its Release build recompiled only Pillar, PillarStore and PillarSync: 113 s and 123 s, against 148 s, 192 s and 364 s uncached.

**What PILLAR-102 changed.** `scripts/test-ios` now keeps `workspace-state.json` when it agrees with `ios/Package.resolved`: every remote package in the state has the identity and revision of a pin, and every pin is in the state. When they differ, which includes a package missing from the file, it deletes the state, and Xcode then fails with the resolver's own error, as before. A stale state is never trusted; an agreeing one only saves the checkout. `scripts/test-test-ios` covers both outcomes. The cache steps then hold `ios/build/DerivedData` again. PILLAR-102's PR (#87) has the two CI runs that measure the result. Its first run (49283573098, no cache to restore) took 432 s from `building for testing` to `unit tests` and 297 s for the unit and UI tests, a ratio of 1.45, with 14 `Checking out` lines.

**Reason.** Every run fetched and compiled the same pinned packages, so minutes of each job went on work whose inputs hadn't changed. Caching folders the scripts already use needs no script change and no new dependency. Keying on the pins means a package change can't run against another version's build.

**Alternative.**

- Prebuilt binaries of GRDB or the Google packages: a new dependency, and binaries nobody here built from the pinned source.
- A cache keyed on every commit: it saves on every run, which adds minutes of upload and fills the 10 GB in a day.
- Caching the tests' DerivedData whole: no measurable gain, as above, while the script deletes the package state.

**Reopen if.** (proposed) Restoring the cache takes longer than the build time it saves, the entries crowd other caches out of the 10 GB, a wrong build is traced to a restored cache, or the restored `ios/build/DerivedData` makes the build no faster than the packages alone did (PILLAR-102's PR has the numbers).
