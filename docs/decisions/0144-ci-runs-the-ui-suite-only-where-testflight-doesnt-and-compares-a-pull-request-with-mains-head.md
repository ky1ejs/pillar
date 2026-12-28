# 0144. `ci.yml` runs the UI suite only for the pushes TestFlight doesn't cover, and compares a pull request with main's head

- **Date:** 2026-12-27
- **Source:** Two of Kyle's answers, both on 2026-12-27, for task PILLAR-312. This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"); the workflow is **`.github/workflows/ci.yml`**, and no other workflow changes.
  - PILLAR-D133, answer A, "Keep it only for the pushes TestFlight doesn't cover". The option reads: "ci.yml's ui-tests job runs on a push to main that selects the app but changes nothing under ios/** or .xcode-version, such as a change to scripts/test-ios alone. TestFlight's job covers every other app change."
  - PILLAR-D136, answer A, "Yes: change it, in PILLAR-312's pull request". The option reads: "PILLAR-312 gains the change: on a pull request the changes job compares the merge commit with its first parent. Its decision record names ci.yml and both changes. One pull request, one test-ios run."
  - PILLAR-D137, in his words: "Use the concurrency mode where we don't cancel active ones but we do cancel pending ones so that only the latest goes". That is the mode `ui-tests` already has (below), so it stays.
- It builds on [0137](0137-pull-requests-run-no-ui-tests-and-main-runs-them-in-ui-tests.md), whose `ui-tests` job it narrows, [0139](0139-testflight-runs-the-ui-suite-before-the-upload.md), whose TestFlight `ui-tests` job now covers most pushes, and [0092](0092-one-diff-check-picks-jobs-and-labels.md) and [0038](0038-ci-tests-only-changed-targets.md), whose diff check it gives a new base on a pull request. It supersedes 0137's "for now, in `ci.yml`" plan to remove the job, and 0092's use of the event's base SHA on a pull request.

**Context.**

- Since 0139, every push to main that changes the app ran the whole UI suite twice on the Mac Studio, about 26 minutes each: once in `ci.yml`'s `ui-tests` and once in `testflight.yml`'s `ui-tests`. Removing `ci.yml`'s job, the first plan, would lose a run: `testflight.yml` starts only on `ios/**` and `.xcode-version`, while `scripts/ci-changed` counts more as the app, such as `scripts/test-ios`, `scripts/check-ios-launch` and `mac-runner.yml` (the cold review of #221, review 6522344962).
- On pull request #220's head `dbc6fb8`, which changes no file of the app, the `changes` job selected `ios` (run 52155901103, job 161277386244). Its log shows `HEAD is now at 9f89214 Merge dbc6fb8... into 81c2335...` and `BASE: 211559eebee1d5452e5dba2ed81306217a4cd119`. Main had moved from `211559e` to `81c2335` with pull request #219, which changes `ios/fastlane`, and the job compared the event's `pull_request.base.sha` with the merge commit, so main's newer commits counted as the pull request's. After the branch merged main, the next run (head `09a4caa`) selected no target.

**Choice.** Two changes to `ci.yml`, with the logic in two scripts its `changes` job runs, each with its own test in `scripts/test-scripts`:

- **`ui-tests` runs on a push to main only when the push selects the app and starts no TestFlight run.** `scripts/ci-ui-tests BEFORE HEAD`, run on a push with main's copy, prints `false` when `scripts/ci-changed` doesn't select `ios`, or when the push adds or changes a file that matches a path of the push trigger in the pushed commit's `testflight.yml` (`ios/**` and `.xcode-version` today). It reads those paths from that file each time, so the two lists can't drift apart; its test also checks that the real file still reads as those two paths, and that `ci.yml` uses the answer. The `changes` job writes the output `ui-tests=false` only on that `false`, and `ui-tests`' `if` skips on it only when `changes` succeeded. Everything else about the job stays: the event, the ref, `runner`'s success, its steps and its 45-minute limit.
- **Which workflow runs the UI suite for each push to main:**
  - a change under `ios/` or to `.xcode-version`: the TestFlight workflow, before its upload;
  - a change to the app that `testflight.yml`'s paths don't name, such as `scripts/test-ios`, `scripts/check-ios-launch`, `scripts/generate-ios-project`, `mac-runner.yml`, `ci.yml` or the API contract alone: `ci.yml`'s `ui-tests`;
  - a change that selects no app target, such as docs or the service alone: neither.
  - TestFlight's monthly run and its runs by hand are untouched: they run its `ui-tests` as before, and `ci.yml` has no part in them.
- **The concurrency group stays as it is,** `ui-tests-main` with `cancel-in-progress: false`: a running job is never cancelled, and the newest waiting job replaces an older waiting one, as 0137 describes. Kyle confirmed this mode on 2026-12-27 (PILLAR-D137).
- **On a pull request, the `changes` job compares the merge commit GitHub tests with its first parent,** main as GitHub merged the branch into it, not with the event's `pull_request.base.sha`. `scripts/ci-targets pull_request HEAD` picks that base, and the check that the pull request's own copies of `scripts/ci-changed` and now `scripts/ci-targets` differ from the base's uses the same base: either differing selects every target. A commit main gained after the branch last merged it then selects no target. On a push nothing changes: the base is the commit before the push.
- **Labels:** `.github/scripts/label-pr` already compares the pull request's head with its merge-base with main, so main's newer commits never gave a label; nothing in the `changes` job reads labels.

**Failure, which fails open.**

- `scripts/ci-ui-tests` prints `true`, so `ui-tests` runs, whenever it can't be sure: a range it can't work out (no base, all zeros, a base the clone lacks or that isn't an ancestor), a `testflight.yml` it can't read or whose push trigger has anything but `branches: [ main ]` and plain paths or `dir/**` folders (no `paths-ignore`, wildcard or negation), more than 300 changed files (GitHub's documentation of `on.push.paths`: "Diffs are limited to 300 files"), or a push whose only match is a deleted file, whose effect on the paths filter it doesn't claim to know. If the script or its step fails, no output is written, and `ui-tests` runs. At worst the suite then runs twice, as before this record; never nowhere.
- `scripts/ci-targets` selects every target when the merge commit isn't a merge of two or its first parent isn't in the clone. If it fails, the step writes no output, the `changes` job fails and every job runs, as before.

**Reason.** The Studio's queue was over an hour, and the second UI run of each app push was about 26 minutes of a slot for nothing TestFlight's run didn't already prove. Reading the trigger's own paths, rather than copying them into `ci.yml`, means a change to one can't leave the other running the suite twice or not at all. Comparing with the merge commit's first parent makes a pull request's targets its own changes, as its "Files changed" tab and its labels already are, so a docs-only pull request behind main stops taking a macOS slot.

**What it costs.**

- A UI break that only a push under `ios/` or to `.xcode-version` shows is reported by the TestFlight workflow, not `ci.yml`: its red run is in that workflow's list, and it blocks the upload (0139).
- A push to main with fewer than all of TestFlight's runs, such as one GitHub cancels while waiting in the `testflight` group behind a newer push, has its UI suite run on the newer commit only, as `ci.yml`'s group already did.
- The engineering rule "pushes to the default branch run every target" is met for the UI suite by the two workflows together, not by `ci.yml` alone.

**Alternatives.** PILLAR-D133's other options removed `ci.yml`'s job outright, losing the run for app changes outside `ios/**`, or kept it for every push, running the suite twice. Copying TestFlight's paths into `ci.yml`'s `if` with a test comparing them would also have kept them in step, but in two places. PILLAR-D136's other options left the base as it was, or moved the fix to its own pull request and a second `test-ios` run.

**Reopen if.** `testflight.yml`'s push trigger changes its form (the test fails and says so); TestFlight stops running the UI suite before its upload; or GitHub changes what a pull request's merge commit is.
