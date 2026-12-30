# 0182. The script-side paths by which a hung UI run ended cancelled are closed; what remains accepted

- **Date:** 2026-12-30
- **Source:** PILLAR-394, from the reviews of #276 (6548594240 and 6550604334) and the loop's sweep of `scripts/test-ios`. It adds to the list of paths decision 0172 leaves accepted ("What stays accepted"); 0172 itself is not edited. It changes no workflow.

**Context.** `ci-complete` accepts a cancelled `ui-tests` on a push to main (Kyle's answer A to PILLAR-D165), and GitHub also reports a job that reaches its `timeout-minutes` as cancelled. So the UI run must end itself with a failure first: `scripts/test-ios --ui-only` stops itself at 2,400 s (decision 0154), 300 s inside the job's 45 minutes. Four things let a hang end cancelled anyway, none needing a workflow edit to close.

**What this changes, all in scripts.**

1. **Downloads before the watcher.** `scripts/generate-ios-project` fetches XcodeGen with `curl` on every CI run before `scripts/test-ios`'s watcher starts, and `scripts/dead-code` fetches Periphery the same way. Both calls now carry `--connect-timeout 20 --max-time 180 --retry-max-time 300`: each try is at most 180 s, and no new try starts after 300 s, so a download takes 8 minutes at most. `scripts/test-generate-ios-project` and `scripts/test-dead-code` fail without any of the three.
2. **The lock reads what the script uses.** `scripts/test-ci-complete` requires exactly one line `TIME_LIMIT=${PILLAR_TEST_IOS_TIME_LIMIT:-$DEFAULT_TIME_LIMIT}` in `scripts/test-ios`, and asks the script for the limit with `scripts/test-ios --print-time-limit --ui-only`, which prints the default from the script's own mode table, in place of reading a line of text. A mode table that gave `--ui-only` the unit tests' 3,000 s now fails the check. It also requires the step that runs `scripts/test-ios --ui-only` to be the last of the `ui-tests` job in `ci.yml`.
3. **`simctl` calls while the simulator is set up.** The calls that list runtimes, list devices and create the simulator ran in the foreground, where the limit's trap cannot reach them (job 162694851561 hung there for 60 minutes on 2026-12-29). Each now runs in the background with a limit of its own, `PILLAR_SIMCTL_TIME_LIMIT`, 180 s, and is killed with what it started; the run fails naming the call.

**What stays accepted, and why.**

- Everything 0172 lists that is outside the script: the checkout and the cache restore steps, and a job that waits 24 hours for a self-hosted runner.
- A step-level `timeout-minutes: 42` on "Run the UI tests" in `ci.yml`, `ui-tests.yml` and `testflight.yml`, which would end a hang anywhere in the script as a failed step. It is a change to three workflows and needs Kyle's yes; it is asked separately (PILLAR-394, criterion 3), and until he answers, the paths below stay accepted.
- Inside the script, the commands the limit's trap still cannot interrupt: the project's generation and the hash check of the API code before the watcher starts, the `simctl` calls that boot, wait for, grant and shut down the simulator, the result bundle's export and the warnings check after the tests, and the `simctl` clean-up when the run ends. These are short and have not hung on CI. A limit of 180 s per bounded call can also delay the run's own limit by up to that long when the limit comes during the call, which the 300 s margin holds.
- A `simctl create` killed part way may leave a half-made simulator on the runner, which the run does not delete (its name is not yet recorded).

**Reopen if** a run ends cancelled on main with no log, or Kyle answers the step-level timeout (yes: the three workflows' edit and a record naming each; no: the paths above stay accepted for good).
