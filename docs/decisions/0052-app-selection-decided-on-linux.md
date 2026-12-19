# 0052. A Linux job decides whether the app is touched, before `test-ios` and `dead-code-ios` take a macOS runner

- **Date:** 2026-12-19
- **Source:** Kyle, in the agent loop's session on 2026-12-19, about run 50550288332, job 155977689321 (PR 99, a change to `.loop/settings.md` only): "I noticed that this job ran on the Mac Studio even though there was no diff and it skipped. Maybe we should avoid using the Mac Studio all together in this scenario by running the diff on GH hosted linux". Asked how: "You can see how I do this on cut/cut-watch, or anything that uses check-diff-paths-action that I own", choosing both `test-ios` and `dead-code-ios`. His yes is Orca decision PILLAR-D47, option A, "Yes, as you said in the session", answered 2026-12-19 23:20 UTC with no note. Task PILLAR-142.
- **Changes:** where decision 0038's selection runs for the app's two jobs, and how they report when the app isn't selected; decision 0050's `test-ios` and `dead-code-ios` jobs gain a second `needs`. The rest of 0038, 0042 and 0050 holds, and they stay as written.

**Context.** `test-ios` and `dead-code-ios` ran `scripts/ci-changed` as their first step, on the runner `mac-runner.yml` had already chosen (0050). A change that didn't touch the app still took a macOS runner, only to skip every step: PR 99's `test-ios` held a Mac Studio VM for 8 s. Pillar's Studio entry has one slot, so that needless job also holds up a real one.

**Choice.** A new reusable workflow, `.github/workflows/app-changed.yml`, has one job, `does the change touch the app`, on `ubuntu-24.04`. It checks out the whole history and runs the step the macOS jobs ran before: `scripts/ci-changed` on the pull request's base and the merge commit (or the pushed range), with every target selected when the PR changes `scripts/ci-changed` itself. It outputs `ios`: `true` when the app is selected, `false` when it isn't or when there is no `ios/` folder. It writes `false` only after `scripts/ci-changed` has run to the end; if the script fails, the step ends before any output is written and the job fails.

- `ci.yml` and `dead-code.yml` each call it as a job named `app-changed`, beside the `runner` job.
- `test-ios` (ci.yml) and `dead-code-ios` (dead-code.yml) take `needs: [ app-changed, runner ]` and the job-level condition `!cancelled() && needs.runner.result == 'success' && !(needs.app-changed.result == 'success' && needs.app-changed.outputs.ios == 'false')`. Their first step no longer runs `scripts/ci-changed`: it checks only that `ios/` exists and logs whether `app-changed` answered. Every later step, and its condition, is as before.
- `scripts/ci-changed` maps `app-changed.yml` to the app, as it does `mac-runner.yml`: it decides whether the app's jobs run.

This is Kyle's yes, recorded in PILLAR-D47, to adding `app-changed.yml`, to calling it from `ci.yml` and `dead-code.yml`, and to these changes to `test-ios` and `dead-code-ios`, despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers nothing else in those files and no other workflow; `mac-runner.yml` is unchanged, so `MAC_CI_RUNNER=github` still sends the jobs to GitHub's `xcode-27`.

**`scripts/ci-changed`, not `check-diff-paths-action`.** Cut's `check-diff.yaml` uses `ky1ejs/check-diff-paths-action@v0.3.0` with a regular expression per area. Pillar keeps `scripts/ci-changed` and runs it on Linux:

- The mapping stays in one place. With the action, the app's paths would live in a workflow's regular expressions while `test-service`, `build-image` and `dead-code-service` still read `scripts/ci-changed`, so two mappings would have to agree.
- The script's rules have no equivalent in a path filter: an unmapped script selects every target (0042); a base the clone lacks, a force-push or an unreadable list of names selects every target; a PR that changes the script selects every target whatever its new copy says (0038).
- `scripts/test-ci-changed` tests the mapping on throwaway repos; a regular expression in a workflow is tested only by the next PR.
- No new dependency, and no action given the job's token (0038's Alternative).

**When `app-changed` fails.** A job whose `needs` failed is skipped unless its condition says otherwise, and GitHub counts a skipped required check as passing, the gap 0050's "Limits" names for `runner`. The condition closes it for `app-changed`: `!cancelled()` lets the macOS job start when `app-changed` failed, and it is skipped only when `app-changed` succeeded with `ios` exactly `false`. A failed, timed-out or cancelled `app-changed` job, or an empty or misspelt output, runs the app's jobs in full, as `scripts/ci-changed` selects everything when it can't work the change out. `!cancelled()`, not `always()`, so a run that is cancelled, such as by a newer push to the same pull request, stays cancelled.

**What a pull request that doesn't touch the app shows.** `test-ios` and `dead-code-ios` are skipped jobs, shown as skipped checks, which pass the ruleset's required `test-ios`. That can't hide a broken run: they are skipped only when `app-changed` ran `scripts/ci-changed` to the end on Linux and it selected no app target, which is the same answer that made them skip their steps before, now given before a runner is taken. A failed or empty answer runs them. Before, the jobs started and reported success with every step skipped; now they report skipped. Both pass a required check in the same way.

**Limits.** 0050's gap for `runner` stays: if the `runner` job fails, `test-ios` and `dead-code-ios` are skipped, not failed, and the condition keeps that rather than starting a job with no runner to run on. Review is still the guard for edits to these workflows and to the mapping (0038). The engineering rules ask for one aggregate job as the required check, failing when a target's job failed or was cancelled; that needs the ruleset changed, which is Kyle's, so the required checks stay as they are.

**Alternative.** Cut's action, for the reasons above. Moving the whole `runner` job behind the answer, so it isn't called when the app isn't selected: it runs on Linux and takes seconds, and its answer is still read only by jobs that run.

**Reopen if.** `scripts/ci-changed` gains a target whose jobs run on macOS, or the ruleset gets an aggregate required check.
