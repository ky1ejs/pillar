# 0048. CI's `test-ios` job caches the Swift packages and what Xcode builds from them

- **Date:** 2026-12-14
- **Source:** Kyle at the intake of goal PILLAR-64, 2026-12-13: "optimize iOS tests below 4 mins", with the constraint "The loop may edit the `test-ios` job in `.github/workflows/ci.yml` for this goal (caching and the like). No other workflow, and no other job in that file." Task PILLAR-66.

**Context.** Every `test-ios` job started from nothing: it fetched the app's Swift packages (57 s in run 49220777005), compiled them and the app for the tests (369 s from `test-ios: testing on` to the first test suite), and `scripts/check-ios-launch` compiled them all again in Release (172 s). The job set no timeout, and one run hung for over an hour on 2026-12-13.

**Choice.** This record is Kyle's yes, quoted above, to these changes to the `test-ios` job in `ci.yml`, despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers nothing else in that file and no other workflow.

- An `actions/cache/restore` step before `Build and test` and an `actions/cache/save` step after it (`actions/cache` v6.1.0, pinned by commit SHA). They cache the two DerivedData folders the scripts already build into, `ios/build/DerivedData` (the tests) and `ios/build/LaunchCheck/DerivedData` (the Release launch check), without their `Logs` and `Index.noindex`. Each holds the packages' git clones and checkouts (`SourcePackages`) and the build products. No script changes.
- The key is `test-ios-<OS>-xcode-<hash of .xcode-version>-<hash of ios/Package.resolved and ios/project.yml>`, with the key up to the Xcode hash as the restore key. A changed pin or project spec restores the newest cache for the same Xcode and saves a new one; a new Xcode starts empty.
- The save step runs only when no cache had the exact key, so a run whose key is unchanged skips it.
- How it is seeded: a cache saved on a pull request's ref is read only by that pull request. Main's push runs save the cache every pull request reads. Until the first push to main after this merges, each pull request saves its own.
- Size: 1.12 GB as GitHub stores it (the first entry, saved by PR #84's first run); about 2 GB on disk (1.1 GB and 1.0 GB, of which 490 MB each is `SourcePackages`). A new entry is saved only when the key changes, so main keeps about one at a time, and GitHub evicts entries unused for 7 days and the least recently used beyond the repo's 10 GB.
- `timeout-minutes: 45` on the job. Runs took 11 to 29 minutes before the cache.

Xcode's own build checks still decide what rebuilds, so a cache that doesn't match the checkout costs time, never a wrong build. The app's own targets always recompile, since a fresh checkout gives their sources new modification times.

**What it doesn't save yet.** `scripts/test-ios` deletes `SourcePackages/workspace-state.json` before the tests, so that a `Package.resolved` missing a package fails the build. With that file gone, Xcode checks every package out again from the cached clones: nothing is fetched, but the checkouts' files get new modification times and every package recompiles for the tests. On PR #84's second run, which restored the first run's cache, the log had no `Fetching https://` line but 14 `Checking out` lines and 168 `[GRDB] Compiling` lines, as many as the first. `scripts/check-ios-launch` keeps the file, and its Release build recompiles only Pillar, PillarStore and PillarSync from the cache (192 s on the first run, 113 s on the second). Follow-up PILLAR-102 changes `scripts/test-ios` to check the resolved file without deleting the state, which this task's scope left out.

**Reason.** Fetching and compiling the same pinned packages on every run spent minutes of each job on work whose inputs hadn't changed. Caching the folders the scripts already use needs no script change and no new dependency, and keying on the pins means a package change can't run against another version's build.

**Alternative.** Prebuilt binaries of GRDB or the Google packages: a new dependency, and binaries nobody built from the pinned source here. A cache keyed on every commit: a save on every run, which is minutes of upload and fills the 10 GB in a day. Caching only `SourcePackages`: saves the fetch but none of the compile.

**Reopen if.** (proposed) The cache's restore takes longer than the build it saves, the entries crowd other caches out of the 10 GB, or a wrong build is traced to a restored cache.
