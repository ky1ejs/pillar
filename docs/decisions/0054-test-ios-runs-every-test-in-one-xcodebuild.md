# 0054. `test-ios` runs the unit and UI tests in one xcodebuild, and runs again only the UI tests that failed

- **Date:** 2026-12-20
- **Source:** Kyle, in the agent loop's session on 2026-12-20, as replan item PILLAR-144 records it. Asked "Which cuts may the loop take?", he chose the option **"One xcodebuild for tests"**, whose text reads: "unit and UI tests in one `test-without-building`, keeping unit tests without retries (by test plan or otherwise)". That choice is the yes for this change. Task PILLAR-146, of goal PILLAR-119; the measurements behind it are in PILLAR-141's task comment of 2026-12-20 00:20 UTC.
- **Changes:** how `scripts/test-ios` runs the tests after `build-for-testing`. Decision 0050's runners, 0051's cache and the `test-ios` job in `.github/workflows/ci.yml` are unchanged.

**Context.** After `build-for-testing`, `scripts/test-ios` ran `xcodebuild test-without-building` twice: once for the unit tests (`-skip-testing:PillarUITests`, no retries, `-collect-test-diagnostics never`) and once for the UI tests (`-only-testing:PillarUITests -retry-tests-on-failure -test-iterations 2`). Each run loads the project, resolves the package graph and installs the app before its first test. On the Mac Studio the UI run alone spent 19, 10 and 14 s before its first test in jobs 155988280188 (A), 155997246227 (B) and 155999108909 (C). The two runs existed to keep the retry policy: a unit test runs once, and a UI test that fails runs once more and fails the run only if it fails twice. The UI tests drive the app through the runner's simulator and can fail to launch or terminate it with no assertion of their own failing; a unit failure is real.

**Choice.**

- **One run of every test.** A run calls `xcodebuild test-without-building` once, with no `-only-testing` or `-skip-testing`, so it runs the scheme's four test targets in its order: PillarTests, PillarStoreTests, PillarSyncTests, then PillarUITests. It has no retry flags, and it keeps `-collect-test-diagnostics never`. Its result bundle is `ios/build/TestResults.xcresult`.
- **A second run only of the UI tests that failed.** When that run fails, the script reads the bundle with `xcrun xcresulttool get test-results tests`. It runs a second time only when all three unit bundles (PillarTests, PillarStoreTests, PillarSyncTests) are in the bundle with result `Passed` and no failure anywhere in them, and every failure in the `UI test bundle` PillarUITests is a failed test case or inside one. Then it runs `xcodebuild test-without-building` again with one `-only-testing:PillarUITests/<class>/<test>` for each failed UI test and nothing else, into `ios/build/UITestRetryResults.xcresult`, also with `-collect-test-diagnostics never`. That run passes the run only if it exits 0 and its bundle's summary (`xcrun xcresulttool get test-results summary`) shows it ran exactly those tests and each passed, since xcodebuild exits 0 having run nothing when an `-only-testing` ID matches no test. A UI test that passes its second run passes, and one that fails both fails the run; a second run that didn't run them all leaves the first run's status. In every other case (a unit test failed, a unit bundle is missing or didn't pass, as a crashed test host can leave one with result `unknown`, a failure the bundle doesn't pin on a UI test case such as a class-level `setUp`'s, a bundle that can't be read, or an identifier not of the form `bundle/class/test`) nothing runs again and the run fails with the first run's status. `scripts/test-ios.test.cjs` has a case for each.
- **What the script reports is kept.** A failed run's status comes back. `UI tests that ran again after a failure:` names the UI tests that had a second run, and only those, whether that run passed or not; it is printed only when the second run's bundle shows they ran. The `.txt` attachments print from both bundles, on a passing and a failing run; a UI test that ran again prints its first run's from `TestResults.xcresult` and its second run's from `UITestRetryResults.xcresult`. A failed background Release build still fails a run whose tests passed, failed tests still stop that build rather than wait for it, and INT and TERM still stop the whole tree. Nothing else reads the bundles: `git grep -n xcresult` finds only `scripts/test-ios`, its node test and `.gitignore`, and CI uploads neither.
- **No line differs by runner.** The change is the same on the Mac Studio and on GitHub's `xcode-27` runner.

**How the retry policy is kept, and what was ruled out.**

- **xcodebuild's own retry** (`-retry-tests-on-failure`, `-test-iterations`) applies to every test of the run it is given to, so one run with it would retry the unit tests too.
- **A test plan**, as Kyle's option names. A plan's repetition settings (Test Repetition Mode and Maximum Test Repetitions) are options of the plan's configurations, and a configuration's options apply to every test target the plan runs; a test target's entry in the plan has no repetition setting of its own. A plan with two configurations, one with retries and one without, runs every target in both, so the unit tests would run twice and still be retried in one of them. A plan would also have meant a new file under `ios/` and a change to `ios/project.yml`, which other open PRs (101, 102, 104) change.
- **Retrying every failed test and then judging the unit ones separately** would still run a failed unit test twice.
- What is left is the task's own exception: a second xcodebuild only on a failing run, for only the UI tests that failed. The policy is the same as before; only where the second run happens moves, from inside the UI run to a run of its own.

**What a failing run loses or changes.**

- **Diagnostics (PILLAR-110).** The one run, and the second run of failed UI tests, use `-collect-test-diagnostics never`, which before applied to the unit tests only. A failing UI test now gets no sysdiagnose and simulator log archive from xcodebuild. On the Mac Studio that collection only ever timed out after 600 s. The failure, its message, its screenshots and other attachments and the result bundle stay.
- **A failed unit test no longer stops the UI tests from starting.** Before, a unit failure ended the run before the UI run began. Now the UI tests run in the same xcodebuild after the unit tests, whatever those did; the run still fails with xcodebuild's non-zero status, and no UI test runs a second time, so a run with a failed unit test takes about as long as a passing one.
- **A UI test's second run is in a new xcodebuild,** which loads the project, resolves the package graph and installs the app again, about 10 to 20 s on the Studio, paid only on a run in which a UI test failed. `SharedApp.start` launches the app when no launched app is running, so a UI test runs alone as it does in order.

**Measure.** The time from the end of the last unit test to the start of the first UI test, read from the `test-ios` log. xcbeautify prints the log in blocks, so the runner's own timestamps can't time it; the stamps XCTest prints can. The span is taken from the last unit bundle's `Test Suite 'All tests' started at` stamp (that bundle's Swift Testing tests, about 2 to 4 s, run after it) to `Test Suite 'PillarUITests.xctest' started at`. On main's two-run script, from jobs A, B and C:

| job | last unit bundle's start | first UI test's start | span |
|---|---|---|---|
| A, 155988280188 | 23:44:42.753 | 23:45:14.042 | 31.3 s |
| B, 155997246227 | 00:04:41.266 | 00:04:53.527 | 12.3 s |
| C, 155999108909 | 00:17:46.467 | 00:18:02.396 | 15.9 s |

The bar for this change, on three Mac Studio `test-ios` jobs that ran its final `scripts/test-ios` and restored a Studio cache: the span under 10 s in each, no `Failure collecting diagnostics` line, and each job under 340 s from start to end. Locally, on this Mac, a one-run span was 9.3 s.

| PR's Studio job | span | `Failure collecting diagnostics` | job, start to end |
|---|---|---|---|
| pending CI | | | |

The three jobs had not run when this record was written; a commit that changes only words fills this table from them.

**Reason.** One xcodebuild loads the project, resolves the packages and installs the app once instead of twice, on both runners, which is the saving PILLAR-141 measured. Running again only the UI tests that failed, and only when nothing else failed, keeps the retry policy exactly: no unit test ever runs twice, and every failed UI test gets one more run.

**Reopen if.** (proposed) Xcode gains a per-target repetition setting in test plans or on the command line, so the second xcodebuild can go; the result bundle's format changes so that failed UI test cases can't be told from other failures; or the second run proves flakier than the in-process retry it replaced.
