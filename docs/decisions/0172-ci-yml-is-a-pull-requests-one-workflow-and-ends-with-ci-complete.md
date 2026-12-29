# 0172. `ci.yml` is a pull request's one CI workflow, and ends with `ci-complete`, the one status that stands for every job

- **Date:** 2026-12-29
- **Source:** Kyle's answer to Orca decision PILLAR-D153, option A, "Yes: one workflow, one closing status", on 2026-12-28 (03:47 UTC); he wrote no words with the answer. The question was "Build one closing status for CI, so main's rules require two checks and stop changing, as you told the Mac app loop?", and it followed what he had told the Mac app loop that day: "Instead of always changing the rules, all CI workflows should begin with diff check and then end with a single complete status, so we aggregate all." The option's consequence names the change: "ci.yml takes in the jobs of scripts.yml and engineering-checks.yml, begins with changes and ends with ci-complete, with the test that keeps its list whole. The pull request changes ci.yml and removes or empties the two other workflows, under a decision record that names each and cites this answer." This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"). The one cancel `ci-complete` accepts, `ui-tests` on a push to main, is Kyle's answer A to PILLAR-D165 on 2026-12-29 ("What `ci-complete` accepts and refuses"). Task PILLAR-356. Builds on 0092, 0107, 0144 and 0147; changes where 0037's `git-lfs` and 0038's `apple-project` run, not what they do.

Kyle's yes covers the changes below and no others. The gate workflows `review-gate.yml` and `pr-events.yml` are not touched, and nor are `ui-tests.yml`, `testflight.yml`, `image.yml`, `pr-labels.yml` and `mac-runner.yml`. Main's rules are not changed here: Kyle changes them, and PILLAR-357 asks him.

## The changes, by workflow

**`.github/workflows/ci.yml`**

- Four jobs move in from the two other workflows, under the same job IDs, so their checks keep their names: `test-scripts` (from `scripts.yml`), and `actions-pinned`, `apple-project` and `git-lfs` (from `engineering-checks.yml`). Each keeps its runner (`ubuntu-latest` for `test-scripts`, `ubuntu-24.04` for the rest), its checkout and its one step, unchanged. None has a `needs` or an `if`: they read files across the repo, so they run on every change, as they did, and start at once rather than after `changes`.
- A new last job, `ci-complete`, with `if: ${{ always() }}` and a `needs` that lists every other job of the file, one a line. Its one step runs `scripts/ci-complete "$GITHUB_EVENT_NAME" "$GITHUB_REF"` with the `needs` context as JSON (`toJSON(needs)`, passed through an environment variable) on its standard input. It has a checkout, for the script, and a five-minute limit.
- The header comment names the moved jobs and `ci-complete`. Nothing else changes: the triggers, the top-level `permissions: contents: read` and `concurrency`, and every other job and step, `test-ios`'s first step `Overflowed from the Mac Studio` included. No job gains a permission, a secret or a trigger, and `ci-complete` reads only `needs`, never the checks API.

**`.github/workflows/scripts.yml`**: removed. Its one job is now `ci.yml`'s `test-scripts`.

**`.github/workflows/engineering-checks.yml`**: removed. Its three jobs are now `ci.yml`'s.

Removed, not emptied: a workflow file must have at least one job, so an "empty" one would keep a job that reports a check of its own, which is what the change takes away, and nothing reads either file. The triggers carried over without change: both ran on `pull_request` and `push` to `main`, as `ci.yml` does, with no schedule, no manual run, no path filter and no `concurrency`, and with the same top-level `permissions: contents: read` as `ci.yml`. One thing does change for the moved jobs: they now fall under `ci.yml`'s `concurrency` (`ci-<pull request number or commit>`, `cancel-in-progress: true`), so a newer push to a pull request cancels the older run's `test-scripts` and repo checks with the rest of it. Before, they ran to the end. On main each push has its own group, as before.

## What `ci-complete` accepts and refuses

`scripts/ci-complete` reads each job's `result` from `needs`, and what `changes` decided from `needs.changes.outputs`. A job passes when its result is `success`. A job that is `skipped` passes only when the workflow chose to skip it, worked out with the same rule as the job's own `if`:

| Job | A skip is accepted when |
| --- | --- |
| `test-service`, `dead-code-service` | `changes` succeeded and said `service=false` |
| `build-image` | the run isn't for a pull request, or as above |
| `test-ios` | `changes` succeeded and said `ios=false`, or `test-ios-tested=true` (`scripts/ci-tested`, 0107) |
| `test-mac` | `changes` succeeded and said `mac=false`, or `test-mac-tested=true` |
| `dead-code-ios` | `changes` succeeded and said `ios=false` and `mac=false`, or `dead-code-ios-tested=true` |
| `ui-tests` | the run isn't a push to main, or `changes` succeeded and said `ios=false` or `ui-tests=false` (`scripts/ci-ui-tests`, 0144) |
| `changes`, `runner`, `test-scripts`, `git-lfs`, `actions-pinned`, `apple-project` | never: each must succeed |

**One cancel is accepted: `ui-tests` on a push to main.** Its result `cancelled` passes when the event is `push` and the ref `refs/heads/main`, and only then; on a pull request, on a push to any other branch and for any other job it fails, and a cancelled `ui-tests` beside any other failure still fails. On main `ui-tests` runs one at a time, and a newer push's run replaces an older push's run still waiting in its queue (0137), which GitHub records as cancelled. The queue always runs the newest waiting commit, so the suite isn't lost: the newer push's run carries it. Before this rule, that failed the older push's `ci-complete` on 7 of main's last 60 pushes (2026-12-27 13:22 to 2026-12-29 12:22 UTC, review 6545638899), a red main with nothing to fix. Source: Kyle's answer A to Orca decision PILLAR-D165 on 2026-12-29, "Yes: accept a cancelled ui-tests on pushes to main only", to the question "On main, should `ci-complete` pass when the only job that didn't finish is a `ui-tests` run that a newer push replaced in its queue?". The script reads the event and the branch from the arguments the step already passes, `$GITHUB_EVENT_NAME` and `$GITHUB_REF`, with no new permission and no read of the checks API.

What the answer gives up: a `ui-tests` cancelled by hand on main passes too. `needs` gives only the result, and the script can't tell a replaced run from one a person cancelled.

**A job GitHub cuts off at its limit is `cancelled` too, so the UI run stops itself first.** PILLAR-D165 asked only about a replaced run, but a job that reaches its `timeout-minutes` reports the same result: `ci.yml`'s `ui-tests` on main in run 52132765833 (job 161203311069, 2026-12-27) ran 45 minutes, and GitHub recorded the job and its step "Run the UI tests" as `cancelled`, with the annotation "The job has exceeded the maximum execution time of 45m0s". That was before 0154. Since then `scripts/test-ios --ui-only` stops itself 2400 s after it starts and exits 124, which fails the step and the job, so a UI run that hangs in its build, the simulator's boot or the tests ends as `failure`, which `ci-complete` refuses. The job has 2700 s; the steps before the script took 5 to 26 s in the jobs measured, and the script's stop takes at most about 100 s (a sample of up to 60 s, then 30 s from SIGTERM to SIGKILL). `scripts/test-ci-complete` keeps it so: it fails unless `--ui-only`'s limit in `scripts/test-ios` ends at least 240 s before `ui-tests`' `timeout-minutes` in `ci.yml`, with `ui-tests` running `scripts/test-ios --ui-only` and no `PILLAR_TEST_IOS_TIME_LIMIT` set in the workflow, and it shows that check failing on copies with a shorter job limit, a longer script limit, the limit set in the workflow and another command.

What stays accepted, since it still ends `cancelled`, and why it is left: a `ui-tests` that hangs where the script's limit can't reach it. Outside the script, that is the checkout or the cache restore step, and a job that waits 24 hours for a self-hosted runner. Inside it, the limit's watcher starts after the project is generated and the API code's hashes are checked, and its signal is handled only between commands, so a hang in those two first steps, in a `simctl` command while the simulator is set up, or in the result bundle's export and the warnings check after the tests would run on to the job's limit. These are short steps that have not hung on CI, and each would hold every push's `ui-tests` until fixed, which shows on main as a run that takes the whole 45 minutes. A step-level `timeout-minutes` on "Run the UI tests", under the job's, would end a hang anywhere in the script as a failed step (by GitHub's documentation; no run here has shown it), but it is an edit to the job's steps, which Kyle's yes to PILLAR-D153 doesn't cover, and it would make main run the UI suite for the merge.

**How it tells the skips apart.** GitHub reports a job as `skipped` both when its `if` said no and when a job it needs failed: `test-ios` and `test-mac` need `runner`, and are skipped when it fails. `needs` doesn't say which. But `changes` publishes what it decided, so the script asks whether anything the workflow decided skips the job; if not, the skip came from a failed or cancelled job it waits for, and `ci-complete` fails, naming the job. It is exact only while each rule matches its job's `if`; the table is the place to check, and `scripts/test-ci-complete` has a case for each row.

**It fails closed.** It also fails on a job that `failure`d or was `cancelled` (the one cancel above aside), on a `changes` that didn't succeed (a failed `changes` runs every job, which can then all pass, but none of its answers can be trusted), and on anything it doesn't know: a result other than `success` or `skipped`, an output that is anything but exactly `false` or `true` where it reads one, a job in `needs` that the script has no rule for, a job of its list missing from `needs`, an event other than `pull_request` or `push`, or `needs` that isn't a JSON object.

**`if: always()`.** `ci-complete` runs whatever the other jobs did, also in a run that is cancelled, where it fails. With `!cancelled()` instead, a cancelled run could leave it skipped, and a skipped job passes a required check. A run is cancelled only by a newer one of the same group, which reports for the newer commit.

**`runner`.** The `runner` job calls the reusable workflow `mac-runner.yml`, so its check is named `runner / choose a runner`; in `needs`, and in the list `ci-complete` waits for, it is the caller's job ID, `runner`, with the result of the called job.

## The list can't fall behind

`scripts/ci-complete --check-list` reads `ci.yml` and fails unless three lists name the same jobs: `ci.yml`'s job IDs (`ci-complete` aside), `ci-complete`'s `needs`, and `JOBS` in `scripts/ci-complete`. It also fails on a `needs` that isn't a block list, a job key it can't read, and an `if` on `ci-complete` other than `always()`. `scripts/test-ci-complete`, which `scripts/test-scripts` runs, runs it on `ci.yml` and on copies with a job added, a job left out of `needs`, a job in `needs` that isn't in the file, another `if`, and `needs` on one line.

## Adding a job

Put it in `ci.yml`, add it to `ci-complete`'s `needs`, and add it to `JOBS` in `scripts/ci-complete` with its skip rule in `skip_reason` (none, if it is never skipped by choice). Change no rule of main's: once Kyle requires `ci-complete`, the new job is covered. `scripts/test-scripts` fails until all three agree, and `ci-complete` fails on a job it has no rule for.

## What stays outside, and why

- `review-gate.yml` and `pr-events.yml`: the review gate. `review-gate` runs main's copy through `workflow_run`, so a pull request can't change it on itself; a status from a pull request's own workflow must not stand in for it. It stays a check of its own, required beside `ci-complete`.
- `ui-tests.yml`: runs the UI suite on a pull request only while it carries the `main-fix` or `ui-tests` label (0138), and is not a required check. A pull request's every run would wait on a label most never get.
- `testflight.yml`: the release, on pushes to main, on schedules (the "hourly run" every 15 minutes, and a monthly one) and by hand (0139, 0146). It is not a pull request's CI.
- `image.yml`: publishes the service's image from main. `ci.yml`'s `build-image` is its pull request side.
- `pr-labels.yml`: labels a pull request from main's copy, through `workflow_run`; it checks nothing.
- `mac-runner.yml`: not a workflow of its own here but the reusable one `runner` calls, so it is inside `ci-complete` through `runner`.

## Meanwhile, and what it gives up

- **Main's rules don't change here.** They require `test-scripts`, `test-service`, `test-ios`, `build-image`, `actions-pinned`, `apple-project` and `review-gate` by name. The first six now all report from `ci.yml`, under the same names, so nothing waits for a check that never comes. `ci-complete` reports too, but nothing requires it until Kyle changes the rules (PILLAR-357), after it has passed on main.
- **Open pull requests cut from older main** keep their old checks only until their next run. A `pull_request` run reads its workflows from GitHub's merge commit (`refs/pull/N/merge`), not the branch, so once this is on main an older pull request's next run, from a push or a reopen, already runs the merged `ci.yml` with `ci-complete`, and no `scripts.yml` or `engineering-checks.yml` unless the pull request changes one of them itself. A merge that conflicts gets no run at all. A re-run of an old run reuses its old merge commit, so it doesn't. So once the rules require `ci-complete`, a pull request with no new run since this merged needs one (a push, or closing and reopening it), not a merge of main.
- **A pull request runs its own copy of `scripts/ci-complete`** and of `ci.yml`, as it does every CI script, so it could loosen the check on itself. Review is the guard, as 0038 says for `ci.yml` and the mapping. `review-gate` is outside its reach.
- **On main, a cancelled `ui-tests` passes, whoever cancelled it** (above, PILLAR-D165), and so does one GitHub cut off at its limit in a step the script's own limit doesn't reach (above). A replaced run's commit has no UI run of its own; the newer commit's run covers it, as a held TestFlight push is covered (0146). `ci-complete` on main also waits for `ui-tests` to end, queue included.
- **The rules repeat the jobs' `if`s.** A change to a job's `if` needs the same change to its rule here; the table and the tests are where a reviewer sees both.

## What a merge of this change does on main

`scripts/ci-changed` selects every target for a change to `ci.yml`, so the pull request's own run runs every job, `ui-tests` aside. On the merge's push:

- `scripts/ci-tested` finds the definitions of `test-ios`, `test-mac` and `dead-code-ios` unchanged, read by `scripts/ci-job-lines` (0169): their jobs, `runner`, `mac-runner.yml` and `ci.yml`'s top-level settings are as they were, since the change only adds jobs and the new ones, `ci-complete` among them, are taken out with every other job; neither side's `ci.yml` has an anchor, an alias or a key it can't split. So it names each of them that passed in the pull request's newest run on a commit with the merge's tree (`test-ios` and `test-mac` only if they ran on the Mac Studio), and main skips those. If main moved on before the merge, it names none, and they run.
- `scripts/ci-ui-tests`, with PILLAR-353's reader (#274, on main), prints `false`: every file the merge changes is CI's own, a workflow other than `ui-tests`' definition, or maps to no app target, and `ui-tests`' definition (the job, `runner` and the top-level settings) is unchanged. So `ui-tests` is skipped, and `ci-complete` accepts that skip by its `ui-tests=false` rule.
- `ci-complete` then accepts those skips, as the table says.

## Reopen if

A job's skip can't be read from what `changes` publishes, a workflow outside this list becomes part of a pull request's CI, or GitHub adds a way for a job to tell a chosen skip from a dependency's failure itself.
