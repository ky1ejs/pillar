# 0092. One diff check in `ci.yml` picks the jobs, and pull request labels come from the same mapping

- **Date:** 2026-12-25
- **Source:** Kyle, in the pillar channel on 2026-12-25: "It seems to me that in Pillar all the CI jobs do their own diff checking to see if they should run. It would be better to do a overall diff check like Cut does and then trigger the right actions. Also, why are PRs like this marked as iOS? https://github.com/ky1ejs/pillar/pull/94 I'm not sure if Cut does this, but I wonder if we could set the labels using this diff step too"
- **Supersedes, in part:**
  - 0038: `test-service` and `build-image` starting on every run to skip their steps with a notice, and `api/` as a whole selecting both targets.
  - 0052: `app-changed.yml`, called by two workflows. Its reasoning stands and now covers every job: the choice is made on Linux, a failed or empty answer runs the job, a skipped job passes a required check, and `scripts/ci-changed` is used rather than Cut's action.
  - 0043 and 0046: the dead code jobs' own workflow, `dead-code.yml`, and how they select their target.
  - 0027: `.github/labeler.yml` and `actions/labeler` as what sets the labels. Which folders carry a label is unchanged, except in `api/`.

**Context.** A pull request ran the diff five times: `test-service`, `dead-code-service` and `build-image` each checked out the whole history and ran the same copied shell block, and `ci.yml` and `dead-code.yml` each called `app-changed.yml`. The labels came from a second mapping, `.github/labeler.yml`. Both mappings gave all of `api/` to both sides. Pull request 94 changes `api/go.mod` and `api/go.sum`, which pin the service's code generator and dead code checker, so it was labelled `ios` and took 21 minutes of macOS runners for `test-ios` and `dead-code-ios`, neither of which reads those files.

**Choice.**

- **One check.** `ci.yml` has a `changes` job on Linux that runs `scripts/ci-changed` once and outputs `service` and `ios`. `test-service`, `dead-code-service`, `build-image`, `test-ios` and `dead-code-ios` are all in `ci.yml`, need `changes`, and are skipped as whole jobs when it succeeded and said `false`. A job's `needs` reaches only its own run, so one check means one workflow. The jobs sit in it directly rather than in called workflows, because a called workflow's checks are named `caller / job`, and `test-service`, `test-ios` and `build-image` are required by those names. The ruleset doesn't change.
- **`api/` by what reads it.** The contract, `api/openapi.yaml`, selects both sides, as Kyle's rule asks (0038), and so does any file in `api/` the mapping doesn't name. `api/go.mod`, `api/go.sum`, `api/go/` and the document's Go tests select the service: `scripts/test-service` and `dead-code-service` read them, and the app's jobs don't. `api/swift/` selects the app: `scripts/test-ios` checks its hash, and no service job reads it.
- **`docs/service.md` selects the service.** The service's `TestDocsExamples` checks its rules against the examples quoted there, so an edit could break that test and skip it. The review of this change found it. It carries no label.
- **Labels from the same mapping.** `scripts/ci-changed --labels` gives a path in `service/`, `ios/` or `api/` the labels of the targets it selects, and `.github/` the label `ci`. Scripts, docs and root files still carry none (0027), even where they select targets: a change to `ci.yml` runs both sides' tests and is labelled `ci` only.
- **The labels are worked out on main's side.** `pr-labels.yml` still starts from `workflow_run`. It checks out main and runs `.github/scripts/label-pr`, which fetches the pull request's commits as git data, never checks them out, and runs main's `scripts/ci-changed` over the names of the changed files. So the mapping is shared, and the diff is run a second time. When the change can't be worked out, no label changes.

Kyle's message is his yes to these workflow edits, which AGENTS.md asks to have recorded: `ci.yml` gains `changes`, `dead-code-service`, `dead-code-ios` and `build-image` and loses its own diff steps; `dead-code.yml` and `app-changed.yml` are deleted; `image.yml` loses `build-image` and its pull request trigger; `pr-labels.yml` runs `label-pr` in place of `actions/labeler`; `mac-runner.yml`'s header comment names its one caller. The gate workflows, `review-gate.yml` and `pr-events.yml`, are untouched.

**Reason.** One answer decides everything, so a job and a label can't disagree about the same file, and a mapping fix lands in one place. Unselected service jobs no longer take a runner.

- **Why the `changes` job doesn't set the labels itself.** It would need a write token in the pull request's own run, which executes the pull request's own copy of the workflow and script. This repo never pairs the two (`github.md` in the engineering rules, "Pull request labels"), and Pillar is public: a fork's run gets a read-only token, so its pull requests would get no labels. Passing the answer to `pr-labels.yml` as an artifact would hand a write-token job a value the pull request chose, and hold the labels until the whole of CI had finished.
- **Why `publish-image` stays in `image.yml`.** The deploy agent on the NAS accepts only an image whose attestation names that file (0016). It publishes on every push to main, whatever changed, as before.

**What is dropped.** The jobs' steps that passed with a notice when `service/`, `ios/` or `service/Dockerfile` didn't exist yet. All three exist, and a job whose folder is gone now fails. The jobs other than `changes` check out one commit, since only the diff needed the history. `image.yml` now selects no target, as `testflight.yml` does: no pull request job runs it. The image's builder is pinned in both files, with a comment in each.

**Limits.** 0050's gap stays: if the `runner` job fails, `test-ios` and `dead-code-ios` are skipped, and GitHub counts that as passing. The engineering rules ask for one aggregate job as the required check, which would close it. Now that the target jobs share a run it could be added, but requiring it is a ruleset change, which is Kyle's. `dead-code-service` and `dead-code-ios` aren't required yet either (0043, 0046). Review is still the guard for edits to `ci.yml` and the mapping (0038).

**Alternatives.** Cut's `check-diff-paths-action`: 0052's reasons against it hold. Calling the other workflows from `ci.yml` as reusable ones: it renames the required checks.

**Reopen if.** (proposed) The ruleset gets an aggregate required check, or `ci.yml` grows enough jobs that splitting it into called workflows is worth renaming the required checks.
