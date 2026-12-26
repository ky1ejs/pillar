# 0101. CI runs the UI tests on three clones of the simulator, and no test run waits to collect diagnostics

- **Date:** 2026-12-26
- **Source:** An agent session on 2026-12-26 that was asked for an analysis of how to make Pillar's CI faster on the Mac Studio, and its user's "Do it" to a pull request with these two changes to `scripts/test-ios`. No workflow is edited.

**Context.** `scripts/test-ios` ran the UI tests one at a time on one simulator. Over CI's 300 runs from 20 to 26 December 2026, the median time from a push to its last job's end rose from 13.3 minutes on the 20th to 37.3 on the 26th. The 16 newest passing `test-ios` jobs, all on the Mac Studio, took a median 24.2 minutes: 876 s in the UI tests (62%), 396 s in the unit tests, 49 s building and 38 s booting the simulator. The UI suite had grown from 57 tests to 86 in about a day, and each added test cost about 16 s on every later run. The Studio has two CI slots, Apple's limit of two macOS VMs on one Mac, so a longer job also makes the next one wait: on the 26th `test-ios` waited a median 11 minutes for a slot. Splitting the tests across more jobs would take more of the two slots, not less.

Separately, a run with a failed UI test waited ten minutes after its last test. Of the 88 newest `test-ios` logs, five had a failed UI test, and in each of them `xcodebuild` returned 601 to 604 s after the UI suite's own end time. In the other 83 it returned within 2 s. One of the five passed, on a retry (run 51837384784, job 160260029943, 31.5 minutes). The other four are jobs 159870645327, 160016783870, 160247269312 and 160375042904. That is the wait PILLAR-110 found in the unit tests ("Failure collecting diagnostics from simulator: Timed out after 600.0 seconds"). The script turned it off there with `-collect-test-diagnostics never`, and said of the UI tests that they "didn't wait". They do when a test fails.

**Choice.**

- **Clones.** `scripts/test-ios` passes `-parallel-testing-enabled YES -parallel-testing-worker-count N` to the UI tests' `xcodebuild` when N, the number of workers, is above 1. `xcodebuild` then makes N clones of the simulator in its own device set, named "Clone 1 of" the simulator's name and so on, boots them, gives each clone whole test classes, and deletes them when its run ends. N is 3 on CI (`CI=true`) and 1 elsewhere, and `PILLAR_UI_TEST_WORKERS` sets it. The unit tests, the one retry of a failed UI test and the launch check are as before.
- **The simulator itself is shut down while the clones run,** and `scripts/check-ios-launch` boots it again. Beside the clones it would only take memory and CPU.
- **Clones left behind are deleted.** A run stopped part way leaves its clones booted. So the script, as it ends, shuts down and deletes the clones of its own simulator, found by name, and no other device.
- **The run says how the machine coped,** in a line such as `test-ios: UI tests took 356 s on 3 clones (lowest memory free 31%, most swap in use 0 MB, highest load 9.80)`, from a sample every 10 s. Read that line before changing N or the size of CI's VM.
- **No diagnostics.** The UI tests' `xcodebuild` gets `-collect-test-diagnostics never` too. What is lost is the sysdiagnose and simulator log archive `xcodebuild` tries to gather after a failed test, which on the Studio only ever timed out. The failure, its message, the result bundle and the attachments stay.

**Why one simulator off CI.** CI's runner is a VM with nothing else in it. The Studio's own sessions share one host with each other and with CI's two VMs, and several of them run `scripts/test-ios` at once. The second measurement below shows what three clones cost there: 8 GB into swap and a load average over 1,000 while they booted, and a CI job beside them 11 minutes longer than usual. So a local run keeps to the one simulator unless it sets `PILLAR_UI_TEST_WORKERS`. This departs from the engineering rule that CI and a local run do the same thing (`any-tech.md`, Repository): they run the same tests, on a different number of simulators. `PILLAR_UI_TEST_WORKERS=3 scripts/test-ios` reproduces a UI test that fails only on clones.

**Measured on the Studio's host,** which has 18 cores. CI's VM is under Limits.

- At `01a7f69`, on an iPhone 18 Pro simulator on iOS 27.0, with the flags above passed to `xcodebuild test-without-building` by hand: 82 of 82 UI tests passed on three clones in 507 s, none retried. The tests' own durations summed to 748 s, 0.94 of the sum of the same tests' median durations in CI's serial runs, so running beside two other clones did not slow a test. One clone ran `ReplyTests` and `ComposeTests`, 427 s of the 748 s. The other two ran 232 s and 89 s.
- With this change, `PILLAR_UI_TEST_WORKERS=3 scripts/test-ios` on the simulator the script makes, CI's iPhone Duo on iOS 27.1: passed. The unit tests took 323 s. 86 of 86 UI tests passed on three clones, none retried, and the run logged `UI tests took 656 s on 3 clones (lowest memory free 28%, most swap in use 8276.38 MB, highest load 1015.40)`. The launch check booted the shut-down simulator again in 2 s. The host was not idle: other sessions had simulators booted and both CI VMs were running jobs. Within two and a half minutes of the clones starting, swap in use went from 0.15 GB to 8.3 GB and the load average passed 1,000. The CI `test-ios` job on main that ran through it (run 51900267622) took 35 minutes against the usual 24.
- A UI test made to fail on purpose, with its retry, on one iPhone 18 Pro simulator: with `-collect-test-diagnostics never`, `xcodebuild` returned 4 s after the suite ended. Without it, it returned 601 s after, logging "Failure collecting diagnostics from simulator: Timed out after 600.0 seconds".

**Limits.**

- Whether three clones fit CI's VM, 6 cores and 8 GB, is shown by CI's own runs of this change and not by the host's. With one simulator the VM had a median 53% of its memory free after the UI tests.
- `xcodebuild` assigns whole classes, and `ComposeTests` alone is about half the suite's time. Three clones cannot finish before it does, until it and `InboxTests` are split into smaller classes. That is a follow-up.
- The clones are not booted under `simctl bootstatus` as the simulator is (PILLAR-111): `xcodebuild` boots them itself. A test that fails for that gets its retry.
- Clones divide the suite's time once. It still grows with every test added.

**Alternatives.**

- Splitting the UI tests across two `test-ios` jobs: each job takes one of the Studio's two slots and repeats the build, so the slot time a push takes rises while jobs already wait.
- GitHub's `xcode-27` runner: on 19 December the same suite took 14 to 23 minutes there and 5 to 6 on the Studio.
- The script choosing shards and running one `xcodebuild` per simulator: it could boot each under `bootstatus` and balance them by known durations, at the cost of shard lists to keep and several result bundles to merge. Not needed unless `xcodebuild`'s own clones prove unreliable.
- A time allowance for each test (`-test-timeouts-enabled`): three test runs in the 88 logs stalled for 252 to 491 s and still passed. A cap low enough to matter would sit near the slowest passing test, 117 s, so it is left out.

**Reopen if.** (proposed) The run's line shows the clones short of memory or CPU on CI's VM, the VM's size changes, UI tests fail on clones that pass on the one simulator, or the big classes are split and another worker count would serve better.
