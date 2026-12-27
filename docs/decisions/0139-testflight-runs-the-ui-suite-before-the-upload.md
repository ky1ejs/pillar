# 0139. `testflight.yml` runs the whole UI suite in a `ui-tests` job, and `upload` waits for it

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D123, option A, "Yes: TestFlight waits for the UI run", answered on 2026-12-27; the option reads: "A build reaches TestFlight only from a commit whose ui-tests run passed, so a UI regression that merged doesn't reach your phone. Uploads come 23 to 46 minutes later than now, and stop while main's UI run is red." And his answer to PILLAR-D125, option A, "In the TestFlight workflow, before the upload", answered on 2026-12-27; the option reads: "testflight.yml gains a ui-tests job on the Mac Studio, and upload runs only after it passes, so no build reaches TestFlight from a commit whose UI run failed, with no new trigger. The UI suite runs on main only when the app changed, one run at a time, as that workflow does today." He wrote no words of his own to either. Task PILLAR-315. This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"). It builds on [0137](0137-pull-requests-run-no-ui-tests-and-main-runs-them-in-ui-tests.md), whose job it moves, and on [0029](0029-testflight-from-github-runner.md) and [0031](0031-testflight-signs-with-match.md); it changes one sentence of [0050](0050-macos-jobs-choose-the-mac-studio-or-github.md) (below), which stays as written.

**Context.** Since 0137, no pull request runs the UI tests; `ci.yml`'s `ui-tests` job runs them on main. PILLAR-D123 A holds each TestFlight upload until the UI run has passed for that commit. A job can wait for a job in another workflow only through `workflow_run` or by reading check results, which the loops may not write, so PILLAR-D125 A moves the run into `testflight.yml`, before the upload.

**Choice.** Three changes to **`.github/workflows/testflight.yml`**, and none to any other workflow:

- **A `runner` job** calls `mac-runner.yml`, as `ci.yml` does, with `contents: read` and no secrets.
- **A `ui-tests` job** runs where `runner` says, with `ci.yml`'s `ui-tests` steps and pinned actions: the checkout, "Select Xcode" on GitHub's runner only, the restore of `test-ios`'s build cache with the same key, restore keys and paths, never a save, and `scripts/test-ios --ui-only`. It has a 45-minute limit, as in 0137. It names no environment, reads no secret or variable, and grants nothing beyond the workflow's `contents: read`. It has no `if`: it runs on every run of the workflow, whether or not `TESTFLIGHT_READY` is `true`, so main's UI run doesn't depend on uploads being on.
- **`upload` gets `needs: ui-tests`.** Its `if`, `vars.TESTFLIGHT_READY == 'true'`, its runner (`xcode-27`), environment, secrets and steps are unchanged, and so are the workflow's triggers, paths, permissions and concurrency.

**How `upload`'s `if` behaves.** GitHub's documentation, read on 2026-12-27. "Workflow syntax for GitHub Actions", `jobs.<job_id>.needs`: "If a job fails or is skipped, all jobs that need it are skipped unless the jobs use a conditional expression that causes the job to continue." "If you would like a job to run even if a job it is dependent on did not succeed, use the `always()` conditional expression in `jobs.<job_id>.if`." "Evaluate expressions in workflows and actions", "Status check functions": "A default status check of `success()` is applied unless you include one of these functions." `upload`'s `if` names none of `success()`, `always()`, `cancelled()` or `failure()`, so GitHub evaluates it as `success() && vars.TESTFLIGHT_READY == 'true'`:

- `ui-tests` passed: `upload` runs when `TESTFLIGHT_READY` is `true`, as before.
- `ui-tests` failed, or timed out: `success()` is false, `upload` is skipped.
- `ui-tests` cancelled (the run was cancelled, or a newer run replaced this one while it waited): `success()` is false, `upload` is skipped.
- `ui-tests` skipped, which happens only when `runner` failed or was skipped: `upload` is skipped, since a skipped needed job skips the jobs that need it.

No case lets `upload` run without a passed `ui-tests` for the same run, and so the same commit. The one skip that is meant is `upload`'s own: while `TESTFLIGHT_READY` isn't `true`, `ui-tests` still runs and `upload` is skipped, as before. `ui-tests` itself has no `if`, so the same default skips it when `runner` didn't succeed.

**Where `ui-tests` runs.** `mac-runner.yml`'s script reads the caller run's event and actors (0050). It takes `push`, `schedule` and `workflow_dispatch` alike as trusted, then sends a run whose actor or triggering actor is a bot to GitHub's `xcode-27`, then follows `MAC_CI_RUNNER` (`github` or `mac`), then sends the rest to the Studio:

- **Push to main that changes the app:** the push's actor; the Studio unless that actor is a bot (a merge made by an app, say) or `MAC_CI_RUNNER` says `github`.
- **The monthly schedule:** the run's actor, the user GitHub associates with the scheduled workflow; the Studio unless that is a bot or `MAC_CI_RUNNER` says `github`.
- **A run by hand:** the person who started it; the Studio unless `MAC_CI_RUNNER` says `github`. A dispatch on a branch other than main runs that branch's UI tests, by someone with write access, as a same-repository pull request does; its `upload` can't reach the `testflight` environment, which only main can use.

`mac-runner.yml`'s header says only callers triggered by `push` or `pull_request` call it. Its script, which decides, treats `schedule` and `workflow_dispatch` as trusted as `push`, and its list of triggers never to call it from (`pull_request_target`, `pull_request_review`, `workflow_run`, `issue_comment`) doesn't include them. `mac-runner.yml` is not changed here; correcting its header needs its own yes.

**What this changes in 0050.** 0050's sentence "What stays off the Studio: `testflight.yml` (0029, 0031: it signs and uploads with secrets)" now holds for `upload` only. `ui-tests` may run on the Studio: it reads no secret and its runs are trusted ones, and `upload`, which holds the signing secrets, still runs only on GitHub's `xcode-27` (0029).

**When it runs, and the cache.** On a push, only when the push changes `ios/**` or `.xcode-version`, the workflow's paths. So the UI run on main runs only when the app changed, and a red UI run isn't shown on a later docs-only commit, which starts no TestFlight run. It also runs monthly and by hand, on the commit those runs check out. It restores the cache `ci.yml`'s `test-ios` saves on main. GitHub's "Dependency caching reference": "Multiple workflow runs in a repository can share caches." "Workflow runs can restore caches created in either the current branch or the default branch (usually `main`)."

**Concurrency.** The workflow's group `testflight`, with `cancel-in-progress: false`, is unchanged: one run at a time, never cancelled halfway. A run now holds the UI suite (about 20 minutes of tests, up to 45 with the build and boot) before its upload (up to 60). A push that lands while a run is going queues a pending run, which waits. GitHub's documentation (`concurrency`): "By default, any existing `pending` job or workflow in the same concurrency group will be canceled and the new queued job or workflow will take its place." So when a third push lands while the second still waits, GitHub cancels the second: that commit's TestFlight run reads **cancelled** on main, with none of its jobs run, so it has no UI result and no upload of its own. The newest commit holds the cancelled one's changes, and its run tests and uploads them.

**For now, two UI runs.** Until PILLAR-312 drops `ci.yml`'s `ui-tests` job, a push to main that changes the app runs the UI suite twice, once in each workflow, on two of the Studio's slots. The two can disagree on a flaky test; the TestFlight run's is the one that holds the upload.

**Reason.** PILLAR-D123 A: a UI regression that merged shouldn't reach Kyle's phone. PILLAR-D125 A: a plain `needs` holds the upload, with no `workflow_run` trigger beside the signing secrets.

**What it costs.**

- Uploads come 23 to 46 minutes later than before, and none comes while main's UI run is red: 0137 counted 1 failure and 2 retry passes in its last 15 full UI runs.
- If the UI suite is red on the 1st of a month, the monthly run uploads nothing; the next green app push or a run by hand does. TestFlight's 90-day limit leaves room for that.
- The monthly run and each run by hand take a macOS slot for the UI suite even when uploads are off.

**Alternatives.** PILLAR-D125's option B: the suite in its own workflow with TestFlight following it through `workflow_run`, a trigger the loops may not write. PILLAR-D123's option B: TestFlight uploads every merge, with no wait.

**Reopen if.** PILLAR-312 drops `ci.yml`'s `ui-tests` job (planned; this record then holds alone); the Mac upload of 0128 lands and needs to wait too (proposed); or main's UI run goes red often enough that holding uploads costs more than the regressions it stops (proposed).
