# 0138. A pull request labelled `main-fix` or `ui-tests` runs the UI suite, in a new workflow, `ui-tests.yml`

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D125, option A, "In the TestFlight workflow, before the upload", answered on 2026-12-27; he wrote no words of his own. The option's consequence includes: "A new small workflow, ui-tests.yml, runs the same job on a pull request labelled main-fix or ui-tests, so a revert is proven before it merges." It follows his answer to PILLAR-D122, option A, "Yes: no UI tests on a pull request", answered on 2026-12-27, whose consequence named "a pull request labelled main-fix" as one place the UI suite runs. Task PILLAR-316. This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"). It builds on [0137](0137-pull-requests-run-no-ui-tests-and-main-runs-them-in-ui-tests.md), [0050](0050-macos-jobs-choose-the-mac-studio-or-github.md) and [0051](0051-test-ios-cache-per-runner.md); it supersedes no record.

**Context.** Since 0137 a pull request's CI runs no UI tests; `ci.yml`'s `ui-tests` job runs them on each push to main. So a pull request that reverts a break, or deletes or converts UI tests, had no way to run the UI suite before it merges. The loops need that run: their merge gate lets a `main-fix` pull request merge past a red main only once the failing check has passed on it. PILLAR-D125's background found it can't be a `labeled` trigger in `ci.yml`: there it would either run every job again on each label, or, with the other jobs skipped, let a skipped job stand in for a required check.

**Choice.** One new workflow, **`.github/workflows/ui-tests.yml`**, and no change to any other workflow:

- **Trigger.** `pull_request` into main, for the activity types `opened`, `synchronize`, `reopened` and `labeled`. Top-level permissions are `contents: read`; it reads no secret.
- **When it runs.** Both of its jobs run only while the pull request asks for it with `main-fix` or `ui-tests`:
  - On `labeled`, only the label just added, `github.event.label.name`, counts. Adding any other label to a pull request that already has `ui-tests` starts nothing.
  - On `opened`, `synchronize` and `reopened`, the pull request's current labels, `github.event.pull_request.labels`, count, so a push to a labelled pull request runs the suite on its new head.
  - Otherwise the `runner` job is skipped by its `if`, and `ui-tests`, which needs it, is skipped too: no job takes a runner, and nothing waits for the Mac Studio.
- **Jobs.** `runner` calls `mac-runner.yml`, as `ci.yml` does; the workflow is triggered by `pull_request` only, as that file's header requires. `ui-tests` runs `ci.yml`'s `ui-tests` steps with the same pinned actions: the checkout, "Select Xcode", the restore of `test-ios`'s build cache with the same key, restore keys and paths (never a save), and `scripts/test-ios --ui-only`, under the same 45-minute limit. It doesn't need `ci.yml`'s `changes` job: a label is a request to run the suite, whatever the change touches.
- **Concurrency.** A run that starts the suite takes the group `ui-tests-pr-<number>` with `cancel-in-progress: true`, so a newer push to the pull request cancels its running UI job. A run that skips both jobs takes a group named for its own run ID, so an unrelated label can't cancel a running suite.
- **Names.** No job has the name of a required check (`test-scripts`, `test-service`, `test-ios`, `build-image`, `actions-pinned`, `apple-project`, `review-gate`), so nothing it skips can stand in for one. The UI job is named `ui-tests`, as on main, since the loops' merge gate matches a check failing on main to the pull request's by name.
- **Mapping.** `scripts/ci-changed` leaves the file unnamed, so it selects no target, as `testflight.yml` and `image.yml` do: no target's jobs in `ci.yml` read it, and a pull request that changes it runs its own copy when labelled. `apple-project` and the other repo checks read every workflow on every change. `scripts/test-ci-changed` has a line for it.

The sentences of GitHub's documentation, read on 2026-12-27, the conditions rest on:

- "Events that trigger workflows", `pull_request`: "By default, a workflow only runs when a `pull_request` event's activity type is `opened`, `synchronize`, or `reopened`." "To trigger workflows by different activity types, use the `types` keyword." `labeled` is among its activity types.
- "Webhook events and payloads", `pull_request`, action `labeled`: "A label was added to a pull request." The event carries that label as `label`.
- "Evaluate expressions in workflows and actions": "`contains(github.event.issue.labels.*.name, 'bug')` returns `true` if the issue related to the event has a label "bug"." "A default status check of `success()` is applied unless you include one of these functions."
- "Workflow syntax for GitHub Actions", `jobs.<job_id>.needs`: "If a job fails or is skipped, all jobs that need it are skipped unless the jobs use a conditional expression". `concurrency`: "To also cancel any currently running job or workflow in the same concurrency group, specify `cancel-in-progress: true`." "The expression can only use github, inputs and vars contexts."

**Reason.** Kyle's answer: a labelled pull request runs the suite in a small workflow of its own, so a revert is proven before it merges. Its own file keeps a label from rerunning the other jobs, and a skipped job here from standing in for a required check. Reading only the added label on `labeled` keeps an unrelated label from spending a 25-minute UI run on the Studio.

**What it costs.**

- Each labelled run takes a macOS slot for about 25 minutes, and each push to a labelled pull request takes another.
- Adding the second of the two labels to a pull request that has the first starts a new run that cancels the first one's.
- `mac-runner.yml` sends a run started by a bot to GitHub's runner (0050), so a label a bot adds, or a bot's push to a labelled pull request, runs the suite on `xcode-27` rather than the Studio.
- Removing the label doesn't cancel a running suite; `unlabeled` isn't a trigger.

**Alternatives.** A `labeled` trigger in `ci.yml`: PILLAR-D125's background rules it out (Context). Requiring `ci.yml`'s `changes` job to select `ios` as well: a label is already an explicit request, and it would add a Linux job to every labelled run.

**Reopen if.** The TestFlight workflow runs the suite before the upload (PILLAR-315) and the loops want the labelled run there instead (proposed); or the loops' merge gate stops matching checks by name (proposed).
