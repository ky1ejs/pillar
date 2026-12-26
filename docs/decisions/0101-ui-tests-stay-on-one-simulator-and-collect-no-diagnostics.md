# 0101. The UI tests stay on one simulator, because CI's VM gains nothing from clones, and no test run waits to collect diagnostics

- **Date:** 2026-12-26
- **Source:** An agent session on 2026-12-26 that was asked for an analysis of how to make Pillar's CI faster on the Mac Studio, and its user's "Do it" to a pull request (#180) for two changes to `scripts/test-ios`: the UI tests on three clones of the simulator, and no wait for diagnostics. CI's own runs of that pull request showed that clones don't pay on CI's VM, so the first change became a setting that is off. No workflow is edited.

**Context.** `scripts/test-ios` runs the UI tests one at a time on one simulator. Over CI's 300 runs from 20 to 26 December 2026, the median time from a push to its last job's end rose from 13.3 minutes on the 20th to 37.3 on the 26th. The 16 newest passing `test-ios` jobs, all on the Mac Studio, took a median 24.2 minutes: 876 s in the UI tests (62%), 396 s in the unit tests, 49 s building and 38 s booting the simulator. The UI suite had grown from 57 tests to 86 in about a day, and each added test cost about 16 s on every later run. The Studio has two CI slots, Apple's limit of two macOS VMs on one Mac, so a longer job also makes the next one wait: on the 26th `test-ios` waited a median 11 minutes for a slot. Splitting the tests across more jobs would take more of the two slots, not less. Running them on several simulators inside the one job looked like the way to shorten it.

Separately, a run with a failed UI test waited ten minutes after its last test. Of the 88 newest `test-ios` logs, five had a failed UI test, and in each of them `xcodebuild` returned 601 to 604 s after the UI suite's own end time. In the other 83 it returned within 2 s. One of the five passed, on a retry (run 51837384784, job 160260029943, 31.5 minutes). The other four are jobs 159870645327, 160016783870, 160247269312 and 160375042904. That is the wait PILLAR-110 found in the unit tests ("Failure collecting diagnostics from simulator: Timed out after 600.0 seconds"). The script turned it off there with `-collect-test-diagnostics never`, and said of the UI tests that they "didn't wait". They do when a test fails.

**Choice.**

- **No diagnostics.** The UI tests' `xcodebuild` gets `-collect-test-diagnostics never` too. What is lost is the sysdiagnose and simulator log archive `xcodebuild` tries to gather after a failed test, which on the Studio only ever timed out. The failure, its message, the result bundle and the attachments stay.
- **One simulator, unless asked.** `PILLAR_UI_TEST_WORKERS` is the number of simulators the UI tests run on at once, and it is 1 unless set, on CI too. Above 1, `scripts/test-ios` passes `-parallel-testing-enabled YES -parallel-testing-worker-count N` to the UI tests' `xcodebuild`, which makes N clones of the simulator in its own device set, named "Clone 1 of" the simulator's name and so on, boots them, gives each clone whole test classes, and deletes them when its run ends. The simulator itself is shut down while its clones run, and `scripts/check-ios-launch` boots it again. A run stopped part way leaves its clones booted, so the script, as it ends, shuts down and deletes the clones of its own simulator, found by name, and no other device.
- **Every run says how much room the machine had,** in a line such as `test-ios: UI tests took 838 s on 2 clones (lowest memory free 22%, most swap in use 836.69 MB, highest load 511.25)`, from a sample every 10 s while the UI tests run. A run on the one simulator logs the same without the clones. That line is the measure to read before trying clones again.

**Measured on CI's VM,** which has 6 cores and 8 GB, by the pull request's own CI runs. Every UI test passed in each, with none retried.

| Simulators | The run's line | Each test against its serial median | `ComposeTests` | Launch check | Job |
|---|---|---|---|---|---|
| 3 clones (run 51906144984, job 160480657139) | `UI tests took 964 s on 3 clones (lowest memory free 15%, most swap in use 2372.06 MB, highest load 850.50)` | 2.16 times as long | 910 s | 70 s | 26.8 min |
| 2 clones (run 51914493369, job 160507166562) | `UI tests took 838 s on 2 clones (lowest memory free 22%, most swap in use 836.69 MB, highest load 511.25)` | 1.65 times as long | 791 s | 136 s | 24.8 min |
| The one (run 51923375384, job 160535735999) | `UI tests took 892 s (lowest memory free 50%, most swap in use 0 MB, highest load 18.68)` | | 467 s | 21 s | 23.9 min |

The last row is this change as it stands, with main merged in: 91 UI tests against the clone runs' 89. The three `test-ios` jobs before the first of these runs, also on the one simulator, took 25.7 to 26.4 minutes. So three clones were slower than the one simulator. Two were no faster: their job falls inside the one-simulator jobs' 23.9 to 26.4 minutes, with the VM in swap and the launch check after them two minutes longer. The VM has no room for a second simulator: every test slows by as much as the clones save, or more. Even the one simulator takes half its memory and a load of 18 on its 6 cores.

**Why the setting stays.** The clones themselves work: every test passed on them, on CI and on the host. What bounds them is the VM's size, which is the Studio's setting in ky1ejs/homelab (`mac/ci/settings.nix`), and what a simulator takes, which the host cuts for its own sessions by slimming it. If either changes, one line of `scripts/test-ios` and one CI run repeat this measurement.

**Why not on the Studio's host either.** The Studio's own sessions share one host, of 18 cores and 64 GB, with each other and with CI's two VMs.

- At `01a7f69`, on an iPhone 18 Pro simulator on iOS 27.0, with the flags above passed to `xcodebuild test-without-building` by hand: 82 of 82 UI tests passed on three clones in 507 s, none retried. The tests' own durations summed to 748 s, 0.94 of the sum of the same tests' median durations in CI's serial runs. So on a machine with room, a test is not slowed by two other clones.
- `PILLAR_UI_TEST_WORKERS=3 scripts/test-ios` on the simulator the script makes, CI's iPhone Duo on iOS 27.1: passed, with 86 of 86 UI tests on three clones, none retried, and `UI tests took 656 s on 3 clones (lowest memory free 28%, most swap in use 8276.38 MB, highest load 1015.40)`. The host was not idle: other sessions had simulators booted and both CI VMs were running jobs. Within two and a half minutes of the clones starting, swap in use went from 0.15 GB to 8.3 GB and the load average passed 1,000. The two CI `test-ios` jobs on main that ran through this session's local runs (runs 51900267622 and 51901116314) took 35 and 37 minutes against the usual 24 to 26.

So a local run with clones can cost every other session and CI more than it saves.

**The diagnostics wait, measured.** A UI test made to fail on purpose, with its retry, on one iPhone 18 Pro simulator: with `-collect-test-diagnostics never`, `xcodebuild` returned 4 s after the suite ended. Without it, it returned 601 s after, logging "Failure collecting diagnostics from simulator: Timed out after 600.0 seconds".

**Limits.**

- `xcodebuild` assigns whole classes, and `ComposeTests` alone is about half the suite's time. Even with room, clones cannot finish before it does, until it and `InboxTests` are split into smaller classes.
- The clones are not booted under `simctl bootstatus` as the simulator is (PILLAR-111): `xcodebuild` boots them itself.
- Each count was measured once on CI's VM, on a host that other sessions were also using.

**Alternatives.**

- Keeping two clones on CI: a job no shorter than on the one simulator, a VM in swap and a slower launch check, with the risk of a UI test failing for lack of room.
- Splitting the UI tests across two `test-ios` jobs: each job takes one of the Studio's two slots and repeats the build, so the slot time a push takes rises while jobs already wait.
- GitHub's `xcode-27` runner: on 19 December the same suite took 14 to 23 minutes there and 5 to 6 on the Studio.
- A time allowance for each test (`-test-timeouts-enabled`): three test runs in the 88 logs stalled for 252 to 491 s and still passed. A cap low enough to matter would sit near the slowest passing test, 117 s, so it is left out.
- Leaving the setting out and keeping only the diagnostics change: less script to carry, but the next try at clones starts from nothing.

**Reopen if.** (proposed) CI's VM gets more memory or cores, its simulators are slimmed, or the run's line shows room to spare on the one simulator.
