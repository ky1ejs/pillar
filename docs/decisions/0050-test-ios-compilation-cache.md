# 0050. The app's test and launch-check builds use Xcode's compilation cache, and CI's `test-ios` job caches its store

- **Date:** 2026-12-14
- **Source:** Task PILLAR-109, PR #91, from Kyle's question in the session of 2026-12-14 (Cut's CI takes about 9 minutes on GitHub's runners, "so over 20 here is not acceptable"). Kyle's yes at the intake of goal PILLAR-64, 2026-12-13, quoted in 0048, covers this change to the `test-ios` job: "The loop may edit the `test-ios` job in `.github/workflows/ci.yml` for this goal (caching and the like). No other workflow, and no other job in that file."

**Extends** 0049. Everything in 0048 and 0049 stands, except that the build cache's key gains a part (below).

**Context.** With 0049's cache, a cached `test-ios` run compiles no package, but it still compiles every source of the app's own targets: a fresh checkout gives each file a new modification time, and Xcode decides what to rebuild by modification time. PR #87's cached builds took 582 s and 728 s.

**Choice.**

- **The setting.** `scripts/test-ios` (on every `xcodebuild` action) and `scripts/check-ios-launch` (on its Release build) pass, on the command line:
  - `COMPILATION_CACHE_ENABLE_CACHING=YES`: Xcode's "Enable Compilation Caching". Each Swift and C compile, and each module build, is stored under a hash of all its inputs, and a task whose hash is in the store has its outputs replayed instead of being run. The hash is of content, not modification time, so a fresh checkout's unchanged files hit.
  - `COMPILATION_CACHE_CAS_PATH=ios/build/CompilationCache`: the store. By default it is `CompilationCache.noindex` inside the DerivedData folder (`xcodebuild -showBuildSettings` on Xcode 27.1 shows `$(DERIVED_DATA_DIR)/CompilationCache.noindex`). Outside both DerivedData folders, it is one store for the Debug and Release builds, and CI caches it on its own key.
  - `COMPILATION_CACHE_LIMIT_SIZE=2G`: Xcode 27.1's default is `0`, no limit. Over the limit, each build starts a new generation of the store holding what it used, and the older generations are deleted (tried on 2026-12-14 with a 300 MB limit: the store settled at about 480 MB and every task still hit).
  - `COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES`: Xcode prints `Cache hit` or `Cache miss` after each cacheable task. Each script counts these and logs the count (`test-ios: compilation cache, build for testing: …`, `check-ios-launch: compilation cache, Release build: …`).

  The names and defaults are from Xcode 27.1's own build settings (`CoreBuildSystem.xcspec` in its Swift Build plug-in, and `xcodebuild -showBuildSettings`) and Swift Build's source (`CASOptions.swift`, for the size format and the default).
- **The cache on CI.** The `test-ios` job restores `ios/build/CompilationCache` before `Build and test` and saves it after, unless the job was cancelled (failed tests still save: what the build compiled is as good as on a passing run). Key: `test-ios-cas-<OS>-xcode-<hash of .xcode-version>-<github.ref>-<UTC date>`. Restore keys: this ref's newest store, then main's (`…-refs/heads/main-`). A run that restored its exact key saves nothing, so each branch saves at most one store a day, and a pull request starts from main's.
- **The build cache's key** gains `compilation-cache`: Xcode rebuilds a DerivedData that was built without the setting from scratch, so the cached DerivedData is saved again once, built with it. Its restore key is unchanged, so an older entry still restores the packages' checkouts.
- **The launch check shares the store.** Locally its Release build, from its cached DerivedData with every source touched, took 9 s without the cache and 3 s with it (all 3 compile tasks replayed); from an empty DerivedData, 496 of 496 cacheable tasks replayed. On CI the cached runs replayed 3 of 3 but took 228 s and 145 s, against 134 s for run 3, which ran 312 tasks: no gain shows there. It stays, because once the launch check's DerivedData is cached it adds only those three whole-module compiles to the store, and keeps them from compiling when their sources didn't change.
- **The time by task type.** `scripts/test-ios` passes `-showBuildTimingSummary` to the build for testing and logs the eight task types that took longest, from the raw log, since xcbeautify drops the summary.

**Measure.** Four runs of PR #91 on 2026-12-14, `test-ios` jobs read with `gh run view <run> -R ky1ejs/pillar --job <job> --log`. "Build" is from `test-ios: building for testing` to `test-ios: building the Release launch check in the background`, both written unbuffered by the script.

| run | caches restored | cacheable tasks replayed / run | build | Release build | job |
|---|---|---|---|---|---|
| 49347538693 | build cache: main's older entry, built without the setting; store: none | 0 / 591 | 1015 s | 820 s (0 / 523) | 35 min 58 s |
| 49355275062 | build cache and store, both saved by run 1 | 26 / 2 | 613 s | 228 s (3 / 0) | 21 min 18 s |
| 49360006923 | build cache from run 1; store: none (a temporary key) | 0 / 346 | 328 s | 134 s (0 / 312) | 10 min 43 s |
| 49362472814 | build cache and store, both saved by run 1 | 26 / 2 | 569 s | 145 s (3 / 0) | 18 min 10 s |

The store held 384,069,894 bytes (366 MiB) as GitHub stores it after run 1, and took 13 s and 10 s to restore and 17 s to save; run 3's store, with no package in it, was 223 MiB. The build cache, rebuilt with the setting, grew from 1,117,572,501 to 1,434,620,470 bytes; it took 41 to 46 s to restore and 51 s to save.

What this shows: the cache works, and the build's tasks are no longer the cost. On the cached runs 26 of 28 cacheable tasks were replayed, and the summed time of all the build's tasks fell from about 130 s (run 3: `SwiftCompile` 79 s over 21 tasks) to about 63 s (run 4: `SwiftCompile` 14 s). But the build's wall time on CI is several times its tasks' time, and varied from 328 s to 613 s between runs of the same code with the same caches. The cached builds were 40% and 44% shorter than run 1's, which had nothing cached, and longer than run 3's, which had the build cache only. The 50% the task asked for is not shown. The rest of the build's time is spent outside its tasks, on a runner whose load was over 300 with the simulator booted beside the build (PILLAR-111 moves the build ahead of the boot).

Locally (Mac Studio, Xcode 27.1), with a cached DerivedData and every source touched as a checkout leaves it, the build for testing took 10 s without the cache and 5 s with it; from an empty DerivedData, 22 s cold and 7 s from the store, with 703 of 703 cacheable tasks replayed.

A DerivedData built with the setting depends on the store: run 3, with run 1's DerivedData and no store, ran 346 cacheable tasks, where the runs with the store ran 2.

**Reason.** A fresh checkout makes Xcode rerun every compile of the app's own targets, though their sources rarely all change; a cache keyed on content replays the ones that didn't. It needs no new dependency, only build settings and cache steps. A task is replayed only when the hash of all its inputs matches, so a changed source can't be served a stale output.

**Alternative.**

- Cut's way, a key per branch that each run deletes and saves again: deleting a cache needs `actions: write`, which the job, running a pull request's code, would hold; that permission also lets it dispatch other workflows, such as the TestFlight one. A key per run instead: one entry per push, which crowds the 10 GB.
- The store in its default place inside `ios/build/DerivedData`: it would be cached with 0049's build cache, which is saved only when the packages or the project spec change, so it would go stale.

**Reopen if.** (proposed) A wrong build is traced to a replayed task, the store's entries crowd other caches out of the 10 GB, or, once the build no longer runs beside the simulator's boot, cached builds on main are no shorter than uncached ones.
