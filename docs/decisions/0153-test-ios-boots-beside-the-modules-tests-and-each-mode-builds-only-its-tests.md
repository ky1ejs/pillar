# 0153. `scripts/test-ios` boots the simulator beside the modules' tests on 6 cores or more, never beside the tests' build, and each mode builds only the test bundle it runs

- **Date:** 2026-12-28
- **Source:** Task PILLAR-345, one step toward Kyle's target in the session on 2026-12-28: "I don't see any reason why now that we have Mac Studio cache for Pillar builds, no UI tests and modules that can be tested on macOS, CI should be below 6 mins".
- **Changes:** the order the script's comments gave from PILLAR-111 (build, then the modules' tests, then the boot alone), which decision 0126 kept when it put the modules' tests before the boot. 0048 to 0051 and 0101 don't decide the order and are unchanged; 0141's compilation cache is what makes the build light.

**Context.** A pull request's `test-ios` on the Mac Studio took 668 s in job 161403549786. The simulator's boot had 62 s of it to itself, after the build for testing (61 s, with the Release build beside it) and the modules' tests (102 s). The boot came last because of PILLAR-111, measured on GitHub's 3-core runner: a booted simulator kept the cores busy for minutes, and the same build took 213 s before the boot and 733 s after it (run 49307690639). The Studio's VM has 6 cores. And the build for testing built the UI test bundle in a `--no-ui` run, which never runs it: `build-for-testing` builds every test target in its scheme, and `-skip-testing:PillarUITests` doesn't change that (tried on 2026-12-28 with Xcode 27.1: the build still compiled 138 tasks of `PillarUITests` and made `PillarUITests-Runner.app`).

**Choice.**

- **The boot.** `scripts/test-ios` never boots the simulator beside the build for testing. On a machine of 6 cores or more it starts `simctl bootstatus -b` in the background as soon as that build has ended, beside the modules' tests and whatever is left of the Release build, and the hosted tests wait for it only if it hasn't finished. On fewer, as on GitHub's 3-core runner, it boots alone after the modules' tests, as before. `--ui-only` runs no modules' tests, so its UI tests wait for the whole boot. The boot is a child of the test run, so an interrupt stops it, and failed modules' tests stop it too. Stopping `simctl` can leave the boot going inside CoreSimulator, so the script's exit still shuts down and deletes a simulator it made; one it didn't make is left booted, as a finished run leaves it. A failed build, or an interrupt during the builds, boots nothing.
- **The core-count rule and the override stay.** The rule stays because GitHub's 3-core runner can still run `test-ios` (decision 0050), and there PILLAR-111 measured a booted simulator tripling a build beside it; the modules' tests start with a 41 s build, which the boot would slow the same way, and nobody has measured otherwise. `PILLAR_BOOT_BESIDE_MODULES=1` or `0` (in place of the first try's `PILLAR_BOOT_BESIDE_BUILDS`) stays because the script's tests need to run each placement whatever cores the machine running them has, and because measuring the other placement on one machine needs it.
- **The schemes.** `ios/project.yml` gains two schemes, `Pillar-NoUI` (the app and `PillarTests`) and `Pillar-UIOnly` (the app and `PillarUITests`), used only by `scripts/test-ios --no-ui` and `--ui-only` for every action. With no mode it still uses `Pillar`, which has both. The app is still built, run, archived and checked for dead code from `Pillar`.
- **Logs.** The script logs when the boot started and beside what ("beside the modules' tests" or "alone"), when it finished, how long the first test waited for it, and how long the modules' tests took.
- **The tests.** `scripts/test-test-ios`'s "SIGINT during the builds" case keeps its check that nothing boots, for both placements, since the boot no longer starts during the builds. A new case interrupts the modules' tests while the boot beside them and the Release build run, and checks that all three stop, each with its child, within 5 s, and that the simulator is shut down and then deleted. The order checks cover both placements and that the build ends before the boot starts, and each mode's checks name its scheme.

**Measured.** On the Mac Studio's CI, phase by phase (from the job logs' own lines; seconds):

| Phase | 161403549786 (PR #224, baseline) | 161405245280 (main) | 161392217554 (main, before the modules' tests) | 161444265555 (this PR, run 1: boot beside the builds) | This PR, run 2: boot beside the modules' tests |
|---|---|---|---|---|---|
| Build for testing | 61 (577 of 666 cacheable tasks hits) | 85 | 34 | 163 (655 of 655 hits) | to come |
| Release build beside it | 77 | not read | not read | 162 | to come |
| Boot | 62, alone | 68, alone | 113, alone | ended 38 s after it began, beside the builds; 0 s waited | to come |
| Modules' tests | 102 | 128 | none | 104 | to come |
| Hosted unit tests | 405 | 493 | 539 | 373 | to come |
| Launch check, with the wait for the Release build | 24 | 28 | 24 | 25 | to come |
| Job, as GitHub times it | 668 | 824 | 726 | 684 | to come |

**Run 1 didn't pay.** With the boot beside the two builds, both took about 100 s longer, though nothing compiled: every cacheable task of the build for testing was a cache hit, and its six slowest kinds of task sum to 38 s. What a booted simulator does in its first minutes took the VM's cores from them. It saved the boot's 62 s, and the hosted tests ran 32 s quicker on a simulator that had settled for over three minutes, but the job was 16 s slower than the baseline. That placement is gone. The run can't tell how much of the builds' slowdown came from the boot and how much from a busy host (it waited 68 minutes in the queue): run 2's build, with no boot beside it, says which.

**What run 2 should show,** against the baseline: the build for testing about as long as alone, near 60 s or less, with 655 cacheable tasks against 666 now that it builds no UI test bundle; the boot ending inside the modules' tests, with about 0 s waited; the modules' tests slower than 102 s by whatever the boot takes from them, the number that decides this placement; the hosted tests near run 1's 373 s rather than 405 s if a minute of settling is enough; and a job of about 620 s. If the modules' tests slow by more than about 55 s, the cut is under criterion 4's 45 s, and the boot beside them doesn't pay either.

**Where the boot goes next.** Once the modules' tests leave `test-ios` (PILLAR-270), nothing is left before the hosted tests but the build for testing, and the Release build beside it until PILLAR-352 takes that out too. Run 1 says the boot doesn't go beside the builds, so it goes back to running alone after the build, and the job pays its 38 to 68 s again: the cut this record makes lapses there. Booting beside the build for testing alone, with no Release build, is the one placement left to measure then; run 1's 100 s on each of two builds says it is unlikely to pay. PILLAR-352 alone moves nothing: the boot stays beside the modules' tests.

**Alternatives.**

- Boot beside the builds, from before the build for testing: tried in run 1, above, and slower by 16 s.
- A test plan per mode, chosen with `-testPlan`. XcodeGen can't write a test plan, so the plans would be hand-kept JSON naming targets by their generated identifiers; two schemes are four lines each in the spec XcodeGen already reads.
- Booting beside the modules' tests everywhere, dropping the core-count rule. Unmeasured on GitHub's 3 cores, where PILLAR-111 measured a booted simulator tripling the build beside it.

**Reopen if.** A Studio run shows the boot beside the modules' tests slowing them by more than the boot saves, the modules' tests leave `test-ios` (PILLAR-270), the Studio's VM gets fewer than 6 cores, or a run on GitHub's runner shows the boot alone costing more than the slowdown beside the modules' tests (proposed).
