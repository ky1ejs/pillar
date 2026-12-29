# 0173. The overflow of `test-ios` to GitHub's runner is off, in `ci.yml`

- **Date:** 2026-12-29
- **Source:** Kyle's answer A to decision PILLAR-D164 on 2026-12-29, "Turn it off", with his words: "But don't use a variable, disable it in the workflow file, I don't want to have to set the var". That is his yes to changing `.github/workflows/ci.yml` for this change, and for nothing else. Task PILLAR-392. This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"). It changes [0142](0142-test-ios-overflows-to-githubs-runner-when-the-studios-queue-is-long.md), which stays as it is, by switching its overflow off; the rest of 0142 stands.

**Context.** [0142](0142-test-ios-overflows-to-githubs-runner-when-the-studios-queue-is-long.md) (pull request #229, merged at 10:11 UTC on 2026-12-29) sends a pull request's `test-ios` to GitHub's 3-core `xcode-27` runner when at least 4 Pillar jobs already wait for the Mac Studio. In the hours after it merged, four `test-ios` jobs overflowed, each with 4 jobs queued, and one passed:

| Pull request | Job | Result |
|---|---|---|
| #274 | 162537854217 | passed, in 29 minutes |
| #276 | 162426865690 | failed after 34 to 38 minutes, on tests the pull request didn't change |
| #277 | 162441294736 | failed the same way |
| #277 | 162548956522 | failed the same way |

The three failures ran at a load of 400 to 620 with over 1 GB of swap. Over all seven no-UI runs ever made on that runner, 3 passed. A re-run of a failed overflowed job goes to GitHub's runner again, so a pull request that overflowed could stay red however often it was re-run.

**Choice.** One change to one workflow, `.github/workflows/ci.yml`, and none to any other:

- The `runner` job passes `mac-runner.yml` the constant `overflow: 'false'` in place of `${{ needs.changes.outputs.studio-overflow }}`. `mac-runner.yml`'s step "test-ios's runner" moves `test-ios` only when that input is `true`, so `test-ios` now runs where the template chooses, as before #229: the Mac Studio for a trusted run, GitHub's runner for a fork, a bot or `MAC_CI_RUNNER=github`. No repository variable is read or needed for it, as Kyle asked, and `MAC_CI_RUNNER` keeps its meaning.
- The `runner` job's `queue` input gains a prefix, "the overflow is off in ci.yml (decision 0173), so this count moves nothing;", before the count, or "no count was made" when there is none. The runner job's log then reads, for instance, "test-ios runs where the step above chose: the overflow is off in ci.yml (decision 0173), so this count moves nothing; 5 jobs of ky1ejs/pillar are queued for pillar-mac, at or over the overflow threshold of 4", and never suggests that a run overflowed when it didn't.
- Comments only: the file's header, the `runner` job (which says how to turn the overflow on again) and `test-ios` say the overflow is off.

**What stays, switched off.** Everything else of 0142: `scripts/studio-queue` and its tests, the `changes` job's step "Count the jobs queued for the Mac Studio" and its outputs, `mac-runner.yml` untouched, and `test-ios`'s first step, `Overflowed from the Mac Studio`, which now never runs: its conclusion is `skipped` on every job, which the tools that count overflows by that step already read as no overflow (0142, "How each overflow is made visible").

**The queue is still counted and logged.** The count costs a few seconds and two kinds of read-only API call (`actions: read`, which `changes` already has for `scripts/ci-tested`) on every run. It is kept because it gives the next decision its data: how often the queue is at or over the threshold, read from the `changes` and runner logs, without turning anything on. The lines `scripts/studio-queue` itself prints in the `changes` job's log, `overflow=true` and its reason, are the script's verdict on the count, which nothing reads any more; they are left as they are, since changing them would change the script and its tests for wording only.

**The lock.** `scripts/test-studio-queue`, which `scripts/test-scripts` runs, reads the real `ci.yml` and fails unless the `runner` job's `overflow:` line is exactly `overflow: 'false'` and nothing in `ci.yml` reads `needs.changes.outputs.studio-overflow`. It also checks itself on two altered copies of `ci.yml`: one with the line as it was before this record, and one where `test-ios` reads the count around the `runner` job. That test is what keeps the overflow from coming back by accident. It is removed, or changed, only by the change that turns the overflow on again, after the yes below.

**Before the overflow is turned on again.** `test-ios` must pass on GitHub's runner, without changes to the tests it runs, on, say, 9 of 10 runs in a row, measured on that runner after the work that makes it pass there (another task). Then it is asked of Kyle as a new decision, and recorded in a new record that changes this one; that change edits the `runner` job's `overflow` line back to the `changes` job's output and the check in `scripts/test-studio-queue` with it. 0142's threshold should be worked out again then too, from the times of that day.

**Alternatives.** Setting `MAC_CI_RUNNER` to `mac`, the switch 0142 provided, turns the overflow off with no edit, but it is a repository variable, which Kyle declined ("I don't want to have to set the var"), and nothing in the repository would show it was set. Removing the count and the step would have dropped the data the next decision needs and a tested mechanism that may be turned on again.

**Reopen if.**

- `test-ios` passes reliably on GitHub's runner (above).
- The Studio's queue grows to where waiting is worse than a red run (proposed).
