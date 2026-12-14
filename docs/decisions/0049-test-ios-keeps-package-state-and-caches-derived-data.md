# 0049. `test-ios` keeps the package state while it agrees with `Package.resolved`, and CI caches the tests' DerivedData

- **Date:** 2026-12-14
- **Source:** Task PILLAR-102, PR #87, a follow-up that PILLAR-66 (decision 0048) named. Kyle's yes at the intake of goal PILLAR-64, 2026-12-13, quoted in 0048: "The loop may edit the `test-ios` job in `.github/workflows/ci.yml` for this goal (caching and the like). No other workflow, and no other job in that file." Kyle's answer A to PILLAR-D35, 2026-12-14, set the measure of the gain (below).

**Supersedes** 0048 for what the `test-ios` job caches, and for its "No script changes" and its rejection of caching the tests' DerivedData whole. Everything else in 0048 stands, including its key, its save rule, its timeout and Kyle's yes, which covers this change to the `test-ios` job as well.

**Context.** 0048 cached `ios/build/DerivedData/SourcePackages` and left the tests' build products out, because `scripts/test-ios` deleted `SourcePackages/workspace-state.json` before the tests. Without that file Xcode checked every package out again, the files got new modification times, and every package compiled again: 14 `Checking out` lines and 168 `[GRDB] Compiling` lines on PR #84's runs that restored the whole folder.

**Choice.**

- **`scripts/test-ios` keeps the state when it agrees with `ios/Package.resolved`.** Every remote package in the state has the identity and revision of a pin, and every pin is in the state. When they differ, which includes a package missing from the file, or when the state is empty or unreadable, the script deletes the state, and Xcode fails with the resolver's own error, as before. A stale state is never trusted; an agreeing one only saves the checkout. If the state is wrong in a way the check doesn't see, Xcode's own out-of-date check still rejects the file (the reviewer tried a package the project needs but the file and state both lack, and a changed requirement in `project.yml`: both fail with exit 74). `scripts/test-test-ios` covers the kept state, a package missing from the file and a different revision.
- **The cache holds `ios/build/DerivedData` again,** without its `Logs` and `Index.noindex`, in both cache steps. The launch check's folder is cached as before.
- **Size:** 1,117,774,227 bytes (about 1.07 GB) as GitHub stores it, against 903 MB for 0048's two folders.

**Measure.** By Kyle's answer A to PILLAR-D35, the build is the time between the script's own `building for testing` and `unit tests` log lines, divided by the same run's unit and UI test time (from `unit tests` to `launching the Release build`) so that the runner's speed drops out. The gain must be at least 25%. xcbeautify holds the build's output and prints it in one burst, so a measure from its `Resolved source packages` line is meaningless.

Two CI runs of PR #87, on `test-ios` jobs read with `gh run view <run> -R ky1ejs/pillar --job <job> --log`, colour codes stripped:

| | run 49283573098 (no cache to restore) | run 49287033939 (cache restored) |
|---|---|---|
| `Checking out` lines | 14 | 1 (`actions/checkout`'s own) |
| `[GRDB] Compiling` lines | 168 | 0 |
| build | 12:15:10.4 to 12:22:22.0 = 431.6 s | 12:34:54.4 to 12:44:36.2 = 581.8 s |
| unit and UI tests | 12:22:22.0 to 12:27:19.2 = 297.3 s | 12:44:36.2 to 12:54:17.6 = 581.4 s |
| ratio | 1.452 | 1.001 |

1.001 / 1.452 = 0.689, so the build is 31% shorter, above the 25% bar. The cached run was slower in seconds because its runner was about twice as slow, which is why the ratio is used. The margin rests on one pair of runs.

**Reason.** Keeping the state stops the packages compiling again, which is what 0048 said kept the tests' build products out of the cache. The check fails closed, so the build can't pass on a `Package.resolved` that lacks a package.

**Alternative.**

- Keeping the state without checking it against the file: a `Package.resolved` missing a package would pass from the remembered state, which is what the deletion was for.
- Leaving the script alone and caching `SourcePackages` only (0048): the packages compile again on every run.

**Reopen if.** (proposed) The restored `ios/build/DerivedData` makes the build no faster than the packages alone did over later runs, restoring it takes longer than the time it saves, a wrong build is traced to a kept package state, or the entries crowd other caches out of the 10 GB.
