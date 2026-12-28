# 0149. `scripts/test-ios` boots the simulator beside the builds on 6 cores or more, and each mode builds only the test bundle it runs

- **Date:** 2026-12-28
- **Source:** Task PILLAR-345, one step toward Kyle's target in the session on 2026-12-28: "I don't see any reason why now that we have Mac Studio cache for Pillar builds, no UI tests and modules that can be tested on macOS, CI should be below 6 mins".
- **Changes:** the order the script's comments gave from PILLAR-111 (build, then boot), which decision 0126 kept when it put the modules' tests before the boot. 0048 to 0051 and 0101 don't decide the order and are unchanged; 0141's compilation cache is what makes the build light enough to share.

**Context.** A pull request's `test-ios` on the Mac Studio took 668 s in job 161403549786. The simulator's boot had 62 s of it to itself, after the build for testing (61 s, with the Release build beside it) and the modules' tests (102 s). The boot came last because of PILLAR-111, measured on GitHub's 3-core runner: a booted simulator kept the cores busy for minutes, and the same build took 213 s before the boot and 733 s after it (run 49307690639). The Studio's VM has 6 cores, and since 0141 its build answers most tasks from the compilation cache (577 of 666 in that job). And the build for testing built the UI test bundle in a `--no-ui` run, which never runs it: `build-for-testing` builds every test target in its scheme, and `-skip-testing:PillarUITests` doesn't change that (tried on 2026-12-28 with Xcode 27.1: the build still compiled 138 tasks of `PillarUITests` and made `PillarUITests-Runner.app`).

**Choice.**

- **The boot.** On a machine of 6 cores or more, `scripts/test-ios` starts `simctl bootstatus -b` in the background just before the build for testing, beside it and the Release build, and the first test waits for it to end. On fewer, as on GitHub's 3-core runner, it boots alone after the modules' tests, as before. `PILLAR_BOOT_BESIDE_BUILDS=1` or `0` picks one either way. The boot is a child of the test run, so an interrupt stops it with the builds, and a failed build or failed modules' tests stop it too. Stopping `simctl` can leave the boot going inside CoreSimulator, so the script's exit still shuts down and deletes a simulator it made; one it didn't make is left booted, as a finished run leaves it.
- **The schemes.** `ios/project.yml` gains two schemes, `Pillar-NoUI` (the app and `PillarTests`) and `Pillar-UIOnly` (the app and `PillarUITests`), used only by `scripts/test-ios --no-ui` and `--ui-only` for every action. With no mode it still uses `Pillar`, which has both. The app is still built, run, archived and checked for dead code from `Pillar`.
- **Logs.** The script logs when the boot started, when it finished and how long the first test waited for it, and how long the modules' tests took.
- **The tests.** `scripts/test-test-ios`'s "SIGINT during the builds" case kept a check that nothing booted, which pinned the old order. It now runs the builds and the boot together until stopped, and checks that the boot and its child stop with the rest within 5 s and that the simulator is shut down and then deleted; a second run with the boot after the modules' tests still checks that nothing boots. The order checks cover both placements, and each mode's checks name its scheme.

**Measured.** On the Mac Studio's CI, phase by phase (from the job logs' own lines; seconds):

| Phase | 161403549786 (PR #224) | 161405245280 (main) | 161392217554 (main, before the modules' tests) | This pull request |
|---|---|---|---|---|
| Build for testing | 61 | 85 | 34 | to come |
| Modules' tests | 102 | 128 | none | to come |
| Boot, alone | 62 | 68 | 113 | to come |
| Hosted unit tests | 405 | 493 | 539 | to come |
| Launch check, with the wait for the Release build | 24 | 28 | 24 | to come |
| Job, as GitHub times it | 668 | 824 | 726 | to come |

The pull request's own run fills in the last column and says whether the boot beside the builds paid. If it slowed the build and the modules' tests by as much as it saved, the boot moves to after the build, beside the modules' tests only, and this record says so with the numbers.

**Where the boot goes next.** Once the modules' tests leave `test-ios` (PILLAR-270) and the Release build and launch check leave a pull request's run (PILLAR-352), the boot needs no move: it starts at the build for testing, which is then the only work before the hosted tests, and the hosted tests start when the longer of the two ends.

**Alternatives.**

- Boot after the build, beside the modules' tests. It hides the boot as well today (102 s against 62 s), but once the modules' tests leave the job the boot is alone again.
- A test plan per mode, chosen with `-testPlan`. XcodeGen can't write a test plan, so the plans would be hand-kept JSON naming targets by their generated identifiers; two schemes are four lines each in the spec XcodeGen already reads.
- Booting beside the build everywhere. On GitHub's 3 cores the build there takes about 420 s with no Studio cache, and PILLAR-111 measured a booted simulator tripling it.

**Reopen if.** A Studio run shows the boot beside the builds costing them more than the boot saves, the Studio's VM gets fewer than 6 cores, or a run on GitHub's runner shows the boot alone costing more than the slowdown beside the build (proposed).
