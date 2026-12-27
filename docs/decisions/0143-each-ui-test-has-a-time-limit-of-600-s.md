# 0143. Each UI test has a time limit of 600 s, and a UI run logs each test as it finishes

- **Date:** 2026-12-27
- **Source:** Task PILLAR-326, from replan PILLAR-325, after main's first `ui-tests` job was cancelled at its limit with nothing in its log. Supersedes one part of 0101: the alternative it rejected, "A time allowance for each test (`-test-timeouts-enabled`)", is now on, for the UI tests. 0101's choices stand.

**Context.** Main's first `ui-tests` job (run 52132765833, job 161203311069) ran `scripts/test-ios --ui-only` and was cancelled at its 45-minute limit. Its log holds nothing from `test-ios: UI tests (a failed test is retried once)` to the cancel, 43 minutes later. xcbeautify writes its output in large blocks when it isn't writing to a terminal, and the UI suite prints too little to fill one before xcodebuild ends; the script's traps, which would log the time and the host line, don't run when CI cancels the job. So nothing said whether a test hung, every test was slow, or tests failed and ran again. A test that hangs had no limit at all: XCTest's time allowance is off unless asked for.

**Choice.**

- **Each UI test run that finishes is logged as it finishes,** by the script itself, from xcodebuild's own lines on their way to xcbeautify, with the test, passed or failed, its time, how many have finished, how long the UI tests have run and the host sampler's newest numbers. A minute in which none finishes gets a line too. A real run showed that xcodebuild writes each test's line the moment the test ends, with its output a pipe; only xcbeautify holds lines back.
- **The UI tests run with `-test-timeouts-enabled YES -default-test-execution-time-allowance 600 -maximum-test-execution-time-allowance 600`.** The unit tests have no limit.

**Why 600 s.**

- XCTest rounds an allowance up to the next whole minute (Apple's documentation of `executionTimeAllowance`), so the limit is a whole number of minutes. The maximum is set to the same, so no test can raise its own.
- The slowest UI test's median in `docs/ui-tests-audit.md` is 61.7 s (`ComposeTests.testFR24SendAndCancelStayWhileTypingAtLargeTextSizes`); 600 s is about ten times that.
- On the Mac Studio's host on 2026-12-27, every UI test spent about 122 s after its `Tear Down` before XCTest reported it (below), and the slowest that passed took 213 s (`AvatarTests.testEverySenderShowsTheirPictureAndOnlyAnOpenedCompanyIsAsked`; 192 s in another session's run); 600 s is nearly three times that.
- 0101 found three test runs that stalled for 252 to 491 s and still passed. 600 s lets such a test pass.
- **xcodebuild gave a test that went over no retry.** In a real run with one test made to sleep 420 s against a 300 s limit, XCTest logged `exceeded execution time allowance of 5 minutes` at the limit, restarted the test runner ("Restarting after unexpected exit, crash, or test timeout"), and started the next test 124 s after the limit; the run ended `Failing tests: SignInTests.testFailedSignInShowsTheError()` with no second iteration, though the run had `-retry-tests-on-failure -test-iterations 2`. So a limit that a slow but working test can reach fails the run outright, and the limit sits above the longest stall seen in a passing test rather than near the slowest median.
- What a hang costs now: the limit plus about two minutes, against the rest of the 45-minute job, where before it held the job to its end.

**The tear-down wait.** In each of seven local runs of this task on 2026-12-27, the last a `scripts/test-ios --ui-only` stopped after ten tests, on an iPhone 18 Pro simulator on iOS 27.0 (and, in another session's run, CI's iPhone Duo on iOS 27.1), each UI test logged its steps within seconds, then `Tear Down`, then nothing for about 122 s before `passed`. A sample of `PillarUITests-Runner` 20 s into the wait had its main thread in `-[XCTestCase _waitForPendingCrashlogsIfNeeded]` and `XCTCrashLogTracker.waitForPendingCrashlogs()`, waiting on an expectation: XCTest was waiting for a crash report it had been told to expect. The simulator's log shows the screen recording stopped and written 15 ms after `Tear Down`, so the automatic screen capture is not the wait. The same wait came with the simulator's diagnostics services turned back on (`sim-full ... telemetry`) and with every slimmed service on (`sim-full`), so slimming is not it either, and with `TEST_RUNNER_XCTCrashReportCollectionTimeout=10` in the environment, which XCTest didn't take. The host was quiet (load 7 to 11). Not ruled out: crashes of other processes of the same name on the shared host, where other sessions run Pillar's UI tests on their own simulators at the same time; the testmanagerd in each simulator is told to watch for crashes of processes named `Pillar`. CI's VM runs one job with one simulator, and the same suite ran at its usual 11 to 12 s a test there on the same day, so the wait is not known to happen in CI. The per-test lines show it if it does: a test that takes about 120 s more than its median.

**Alternatives.**

- 300 s, about five times the slowest median: a test that stalls as 0101's did would fail the run, with no retry.
- XCTest's default of 600 s with only `-test-timeouts-enabled YES`: the same number, but a test could raise its own allowance past it.
- Reading the progress from the result bundle while the tests run, or from `ios/build/xcodebuild.log` with `tail -f`: a second reader of a file that has to be told when to stop, where the pipeline's reader ends with xcodebuild.
- Making the script stop itself before CI's limit: out of the task's scope.

**Reopen if.** (proposed) A UI test needs longer than 600 s; xcodebuild starts retrying a test that went over, which would allow a lower limit; or the cause of the tear-down wait is found.
