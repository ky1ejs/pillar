# 0141. The Mac Studio's jobs use Pillar's Swift packages and compiled code from the Studio's own disk

- **Date:** 2026-12-27
- **Source:** Kyle, in an agent session on 2026-12-27: "Let's add build and Swift PM cache for both Pillar and Cut on HomeLab CI for Mac Studio." Then, told that Pillar's jobs there already reused builds and packages through GitHub's cache and that more caching could save a minute at most: "lets just assume that we should have the caching locally for SPM and build for Pillar and other options". This is the record `AGENTS.md` asks for: his yes to the changes below in `ci.yml`, `testflight.yml` and `ui-tests.yml`. His merge of the pull request confirms it.
- **Changes:** 0048, 0049, 0051, 0137, 0138 and 0139, for a job that finds the Studio's caches: it neither restores nor saves GitHub's build cache. They hold as written for GitHub's runner, and for a Studio job without the Studio's caches. What else those records decide stands, and 0050 and 0107 are unchanged.

**Context.** The Studio's shared CI can now keep two caches for a public repository (ky1ejs/homelab, `mac/ci/DESIGN.md`, D13): SwiftPM's own, at `~/Library/Caches/org.swift.swiftpm`, and Xcode's compilation cache, in the folder it names in `CI_COMPILATION_CACHE`. Each job starts with a copy of what they hold. Only a job of a push to main that succeeds, on its first attempt, changes what later jobs start with. The Studio learns which job that was from GitHub, which records that a run came from main only because Pillar's workflows call `mac-runner.yml` by path. So a pull request's code can't put anything there.

Until now a Studio job restored DerivedData from GitHub's cache. That took a median 22 seconds in 60 runs from 19 to 27 December. The packages in it were reused, but the app's own code was compiled again in every job, since a fresh checkout gives every file a new time.

**Choice.** In the four jobs that run `scripts/test-ios` where `mac-runner.yml` chooses: `test-ios` and `ui-tests` in `ci.yml`, and `ui-tests` in `testflight.yml` and in `ui-tests.yml`:

- **A new step, "Look for the Studio's caches",** says whether `CI_COMPILATION_CACHE` is set. The Studio sets it when it keeps a compilation cache for Pillar and the folder is ready in the job, even one that is still empty. It says nothing about the packages, which SwiftPM looks for by itself and downloads when they aren't there.
- **"Restore the build cache" runs only when they aren't found,** and so does `test-ios`'s "Save the build cache".

Nothing else in the three workflows changes: no trigger, permission, secret, runner or required check. And in the scripts:

- **`scripts/test-ios` and `scripts/check-ios-launch`** build with Xcode's compilation cache in that folder when the variable is set, up to 3 GB, and log how many tasks it answered. With the variable unset, as on GitHub's runner and on a person's Mac, nothing changes.
- **`scripts/dead-code` doesn't use it.** A result taken from the cache writes no index, so Periphery would pass code it never saw. A test keeps it so. `dead-code-ios` runs on GitHub's runner since 0107, so this matters only if it moves back.
- **The TestFlight upload doesn't use it.** It runs on GitHub's runner, where the variable is unset.

**Reason.** The compilation cache finds a result by a hash of everything that went into it, so a fresh checkout doesn't defeat it, and an old cache costs time, never a wrong result.

The warnings check (0065) reads warnings from the build's log, and a file answered from the cache isn't compiled again. That doesn't hide a warning in CI, because only jobs that succeeded fill the cache, and `test-ios` and `ui-tests` both fail on a warning in the app's code. So the cache must never be saved from a failed job. Xcode's build system also stores a compile's messages with its result and prints them again (read in the source of `swiftlang/swift-build`), but no run here has shown it.

The build was measured on the Studio on 2026-12-27 (pull request 222, job 161210339240), building for testing on a DerivedData folder that already held a build:

| Build | Seconds | Tasks answered |
|---|---|---|
| As now: a fresh checkout | 39 | none |
| As now: one app file edited | 27 | none |
| An empty compilation cache | 49 | 0 of 648 |
| A full one, a fresh checkout | 10 | 48 of 49 |
| A full one, one app file edited | 15 | 42 of 49 |
| A full one, a `PillarStore` file edited too | 9 | 42 of 49 |

The cache was 671 MB. A job now starts with no DerivedData, which that run did not measure: the packages are then checked out from SwiftPM's cache, and their results come from the compilation cache too.

**What it gives up.**

- The first Studio jobs after the caches are turned on or emptied compile everything and download every package, until a push to main fills them.
- Since 0107, a push to main whose pull request passed on the same tree skips `test-ios`. `ui-tests` still runs, and fills the packages and the tests' build. The Release build's results are then refreshed only by the pushes that do run `test-ios`, so that build, which runs beside the tests, is answered less often. And the last job of a push to finish replaces the whole cache with its own, so a `ui-tests` that started before `test-ios` saved, and ends after it, drops the Release build's new results. That costs time alone.
- GitHub's `-studio` build cache is no longer refreshed, and GitHub deletes it 7 days after its last use. A Studio job that finds no local caches after that builds from nothing, and saves a new one.

**Alternatives.**

- Keep DerivedData on the Studio's disk instead. Its reuse goes by file times, so the app's own code would compile again, as now.
- Use both. The restore would take its 22 seconds to save package checkouts that SwiftPM's local cache already makes quick.
- Xcode's compilation cache through GitHub's cache (pull request 91): still open, and it would serve GitHub's runner too. This record's settings are that pull request's, but for the folder, the limit, and the remark for each task, which the log's own count makes unnecessary.

**Not tested yet.** A Studio job that starts with what an earlier one saved, one with no DerivedData at all, and the tests' build and the Release build using one cache at the same time, which `scripts/test-ios` does. The first Studio runs after the caches are turned on show all three, in the "compilation cache" lines of the job's log and its build times.

**Reopen if.** The Studio stops keeping caches for public repositories, or a Studio job's log shows the compilation cache answering few of its tasks on an unchanged tree (proposed).
