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
- **The launch check shares the store.** (filled in from the CI runs)

**Measure.** (filled in from the CI runs)

**Reason.** (filled in)

**Alternative.**

- Cut's way, a key per branch that each run deletes and saves again: deleting a cache needs `actions: write`, which the job, running a pull request's code, would hold; that permission also lets it dispatch other workflows, such as the TestFlight one. A key per run instead: one entry per push, which crowds the 10 GB.
- The store in its default place inside `ios/build/DerivedData`: it would be cached with 0049's build cache, which is saved only when the packages or the project spec change, so it would go stale.

**Reopen if.** (proposed) A wrong build is traced to a replayed task, the store's entries crowd other caches out of the 10 GB, or a cached run's build is no shorter than an uncached one's.
