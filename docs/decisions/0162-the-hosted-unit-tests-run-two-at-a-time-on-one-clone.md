# 0162. The hosted unit tests run two at a time, on one clone of the simulator

- **Date:** 2026-12-28
- **Source:** Task PILLAR-346. Kyle, in the session on 2026-12-28: "I don't see any reason why now that we have Mac Studio cache for Pillar builds, no UI tests and modules that can be tested on macOS, CI should be below 6 mins", and later that day, "it seems like tests are getting gradually slower. mainly the unit test one, which is now gone above 12 minutes." The task's criterion 2 names workers for the hosted bundle as one way to cut its time.

**Context.** On the Mac Studio's 6-core VM, `PillarTests` ran one test at a time: in main's five newest `test-ios` jobs before this record (161791718006, 161912777814, 161917882330, 161945021177, 161977331143) its suites' times summed to the bundle's wall time to within 2 s, 338 to 394 s, and the whole hosted phase took 396 to 476 s. Most of that time the tests wait, on WebKit's own processes and on their own `Task.sleep`s, while the VM's other cores stay idle. Xcode turns Swift Testing's parallelization on only with parallel testing, and parallel testing on a simulator runs the bundle on clones of it.

What was measured, locally on the Mac Studio's host, on the build at `3826419` and an iPhone 18 Pro on iOS 27.0, by the result bundle's action log ("Launch PillarTests", the test host's run) and its test results:

| Run | Tests at once | Clones | Test host's run | Result |
|---|---|---|---|---|
| Today's | 1 | none | 336 s | 499 passed |
| Parallel testing, no cap | about 40 suites | 1 | 194 s, then a second launch of 177 s after the host stopped | 6 failed, all on their own waits or time limits; 630 s in all |
| Parallel testing, cap 1 | 1 | 2 asked for, 1 used | 336 s | 499 passed |
| **Parallel testing, cap 2** | **2** | **1** | **259 s** | **499 passed** |
| Parallel testing, cap 3 | 3 | 1 | 250 s | 499 passed |
| `scripts/test-ios --no-ui`, cap 2 (this record's default) | 2 | 1 | 392 s for the whole unit phase, against 595 s before | 499 passed, no warnings |

xcodebuild gave all of Swift Testing's tests to one clone even when it made two, so clones alone don't divide the bundle: the cap on Swift Testing's width does. Three at once gained 9 s over two, as `MailWebPageTests`, which is `.serialized` and about 170 s of tests at either width, became the run's long pole.

**Choice.**

- `scripts/test-ios` runs the hosted unit tests with `-parallel-testing-enabled YES -parallel-testing-worker-count 1` and hands the test host `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH`, through xcodebuild's `TEST_RUNNER_` prefix, at `PILLAR_UNIT_TEST_WIDTH`: 2 unless set. 1 runs them as before, one at a time on the simulator itself, with no parallel testing.
- On a clone, the simulator itself is not booted for the unit tests: xcodebuild clones it and boots the clone, so one simulator runs at a time, as 0153 asks of the boot. The script boots the simulator after the unit tests when UI tests follow, and with `--no-ui` the launch check boots it, as it boots any simulator that is shut down. The paste permission is granted at that boot, as before.
- The UI tests are unchanged: one simulator unless `PILLAR_UI_TEST_WORKERS` asks for more (0101).
- On a clone xcodebuild writes a line for each test, or each case of a test with arguments, as it ends, and none as one starts, in blocks a minute or more apart. So the allowance of 0154 holds between results there: no result for `PILLAR_UNIT_TEST_ALLOWANCE` seconds stops the unit tests, naming the last result. The script's per-test lines, the slowest tests and the result bundle's counts are kept; a hung test's own name is no longer in the stop's line on a clone, only the last test that ended before it.
- The clones are found and stopped by their name, "Clone <n> of <simulator>", as 0101's are: a stop ends the app in them, and a run stopped part way deletes any it left.

**Why.**

- Two at once took 77 s off the test host's 336 s locally, with every test passing, and three took 9 s more at a cost the 6-core VM would feel more than the host did. Two is the width that pays without crowding the VM.
- No test changes. A suite whose tests can't run beside each other was already `.serialized`, and the two that hold the key window across `await`s already take turns through `KeyWindowTurn`, written for parallel testing (`ios/PillarTests/ViewRendering.swift`).
- It doesn't go against 0101: that record keeps the UI tests on one simulator because two or three clones of a UI run put the VM into swap. Here one clone runs, in place of the simulator rather than beside it.

**Alternatives.**

- No cap: failed six tests on their own waits, and was slower.
- Clones without a cap on width: xcodebuild put every Swift Testing test on one clone.
- Two simulators, each running half the bundle by `-only-testing`: two boots side by side, which 0153 found slows both, two simulators in 8 GB, and the script's progress and allowance would have to follow two xcodebuilds at once.
- Shortening `MailWebPageTests`' own waits: most prove that nothing loads within a time, which a shorter time weakens, and the file moves with PILLAR-272.

**Reopen if.** (proposed) A run on CI fails a test that passes one at a time; the VM swaps during the unit tests; Swift Testing's experimental width setting is removed or renamed (the run then goes back to no cap, which fails tests); or Xcode starts dividing Swift Testing's tests among clones.
