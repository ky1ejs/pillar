# 0154. `scripts/test-ios` stops itself before CI's limit, each unit test has an allowance of 300 s, and a run logs its phases, tests and host

- **Date:** 2026-12-28
- **Source:** Task PILLAR-339, from Kyle's answer to PILLAR-D138 on 2026-12-27: "The non-UI job, which PRs run, should really be able to run in time on GH CI. That's insane that it can't. Something is wrong with the job/script/test scope I assume." The runs below are on the draft pull request #235, which PILLAR-D134 A allows and which is never merged. Supersedes one part of 0143: "The unit tests have no limit." 0143's other choices stand.

**Context.** Pull request #229's `test-ios --no-ui` (run 52159330700, job 161288462678) ran on GitHub's `xcode-27` runner, 3 cores and 7 GB, and was cut off at the job's 60-minute limit. GitHub kept no log of it: its logs API answers 404, as it did for #196's two jobs. Nothing said whether the tests were slow throughout, one test hung, or the Release build beside the tests' build starved them. A Swift Testing test had no limit at all: XCTest's time allowance, which 0143 turned on for the UI tests, doesn't reach Swift Testing, and Swift Testing's own `.timeLimit` stops only a test that awaits.

**Choice.** In `scripts/test-ios`, on every run:

- **A time limit for the whole run,** `PILLAR_TEST_IOS_TIME_LIMIT`, default 3000 s (50 minutes; 0 for none). At it the script says which phase it was in and for how long, the tests running and the slowest so far, where the background Release build was, the busiest processes and xcodebuild's last lines, stops everything it started and exits 124.
- **An allowance for each unit test,** `PILLAR_UNIT_TEST_ALLOWANCE`, default 300 s (0 for none), kept by the script from xcodebuild's own lines. A test that runs past it while no other test finishes stops the unit tests, and the run fails, naming it. A test past it while others finish is one whose end line the reader missed (the unit tests run one at a time), so it gets one line and no stop.
- **How a stop goes,** at the allowance or the time limit: a 5 s `sample` of the app's process, printed in the log; the app is ended in the simulator, since xcodebuild waits on it and isn't its parent; then SIGTERM to xcodebuild and everything under it, and SIGKILL `PILLAR_TEST_STOP_GRACE` seconds later (default 30) to anything left. The run's last line says why it stopped.
- **What a run logs, straight to stderr,** so a run cut off still shows where it was: each phase's start and end with the time and the seconds into the run, the Release build's too; each unit test as it finishes, with its time, as 0143 does for the UI tests; a line each minute no test finishes (`PILLAR_TEST_QUIET_SECONDS`, which replaces `PILLAR_UI_QUIET_SECONDS`); each test bundle's start and end with its count, the ten slowest tests, and the bundles and counts the result bundle holds, with "no UI test bundle ran" for `--no-ui`; and the host's cores and memory at the start and every `PILLAR_HOST_LOG_SECONDS` (default 60) its free memory, swap, pages swapped out, pressure, load and busiest processes.

**Why.**

- **The log has to survive.** 3000 s leaves the job's setup and clean-up 10 of its 60 minutes. Run 1 (run 52185481006, job 161372721762, cold) proved it: `threeDomainsAreAskedAtOnce(signsOut:)` hung, the allowance stopped it at 321 s, and the job ended at about 40 minutes with its whole log, which named the test. The hang was in the test's own fake transport, which spun once cancelled and took all three threads of Swift's cooperative pool on 3 cores (fixed in the test, `7c3b677`).
- **The stop has to end within about a minute.** In run 1, xcodebuild took 618 s to end after SIGTERM while the app spun; the app is no child of xcodebuild, so stopping xcodebuild's tree never reached it. Ending the app first, then SIGKILL after 30 s, fixes that (`34313ee`).
- **300 s per unit test** is about 17 times the slowest test's 17.7 s on the Studio (`docs/ci-speed.md`, section 1.2). On GitHub's runner the slowest test took 85.3 s in run 4, all its cases together, and no test came near 150 s in run 2.
- **The lines told the causes apart.** Run 2 (run 52197472427, job 161411284204, cold, 2,280 s) ran to the end and failed two tests under load of 290 to 390 on 3 cores; the lines showed a test's own wait of 500 tries, about 5 s, too short there (fixed in the tests, `d78eac5`). Run 4 (run 52227555862, job 161507666852, cold) passed in 1,973 s: 413 s for the tests' build with the 459 s Release build beside it, 289 s for the modules' tests, 61 s for the boot, 97 s for the paste grant, 161 s before the first test, 970 s for the hosted tests and 50 s for the launch check. Memory never ran out (lowest free 22%, swap at most 371 MB), and during the builds the load was 23 to 60: the second build doesn't starve the tests, since they don't overlap it.
- **The scope was right.** Run 4's result bundle: `PillarTests` ran 839 tests, all passed; `scripts/test-modules` ran 278. No test of `ios/PillarUITests` ran.

**Alternatives.**

- Raising the job's limit on GitHub's runner: a workflow edit on main, and a run that goes wrong still leaves no log once it reaches the new limit.
- Swift Testing's `.timeLimit` on each suite: it stops only a test that awaits, and a test that spins, as run 1's did, never yields.
- Reading the progress from xcbeautify's output: it holds lines back in large blocks off a terminal (0143).
- A lower allowance, such as 120 s: parameterised tests' cases count together in one test's time here, and run 4's slowest was 85.3 s.

**Reopen if.** (proposed) A unit test needs longer than 300 s on GitHub's runner; CI's job limit changes from 60 minutes; or Swift Testing gains a limit that stops a test that doesn't await.
