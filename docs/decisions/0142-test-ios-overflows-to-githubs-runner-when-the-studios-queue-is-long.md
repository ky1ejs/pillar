# 0142. `test-ios` goes to GitHub's runner when 4 or more Pillar jobs already wait for the Mac Studio

- **Date:** 2026-12-27, threshold worked out again from measured times on 2026-12-29
- **Source:** Kyle, in the session on 2026-12-27. First: "Maybe in Pillar, we could have a failover that when jobs are piling up and taking too long we then failover to GH runners?" Then: "where are we with the failover change? My fear is that failing over won't make enough pain for us to fix why it's failing over. We need this change asap, the queue is still getting out of contorl". The second is his yes to the workflow changes below. After the task started he added: "we should track failovers, perhaps we can do that in the homelab's new charts". On 2026-12-28, his answer A to PILLAR-D154: "Keep it, with the threshold from the measurement", with the note "But can we make it quicker? As decided before, this is a very long time". Task PILLAR-332, a replan of PILLAR-331. This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"). It builds on [0050](0050-macos-jobs-choose-the-mac-studio-or-github.md), which chooses between the Studio and GitHub's runner, and on [0051](0051-test-ios-cache-per-runner.md), a cache for each runner. It supersedes no record.

**Context.** In the 24 hours before PILLAR-332 was written, on 2026-12-27, the Studio's two CI slots were busy 95% of the time, a Pillar job was waiting 91% of the time, and the 90th percentile of the wait was 93 minutes. The Studio's diagnostics (`get_ci`, read 2026-12-29 08:43 UTC) give, over the last 24 hours, a Pillar job waiting 76% of the time with a 90th-percentile wait of 78 minutes, and over the last 7 days 62% and 86 minutes. Since [0137](0137-pull-requests-run-no-ui-tests-and-main-runs-them-in-ui-tests.md), `test-ios` on a pull request runs no UI tests. `mac-runner.yml` already chose GitHub's `xcode-27` for some runs, and `test-ios` already had the steps for both runners.

**Choice.** Changes to two workflows, and none to any other:

- **`.github/workflows/ci.yml`:**
  - The `changes` job gets a step, "Count the jobs queued for the Mac Studio", which runs `scripts/studio-queue` with the job's own token. The job already had `actions: read`, for `scripts/ci-tested`. The step has `continue-on-error: true` and a 2-minute limit. Its answer becomes two new outputs of `changes`: `studio-overflow` and `studio-queue` (the count and the threshold, as text).
  - `runner` now `needs: changes`, with `if: ${{ !cancelled() }}` so a failed `changes` still runs it, and passes the two outputs to `mac-runner.yml` as the inputs `overflow` and `queue`.
  - `test-ios` reads the runner job's new `test-runs-on` and `test-studio` outputs in place of `runs-on` and `studio`: in `runs-on`, the "Select Xcode" step's `if`, and the build cache's key and restore keys. A `test-ios` sent to GitHub's runner therefore runs as one `mac-runner.yml` sends there for any other reason: the hosted runner, "Select Xcode", and GitHub's cache key, without `-studio`. The Studio's own caches ([0141](0141-studio-jobs-use-the-studios-own-caches.md)) aren't there, so it restores GitHub's cache.
  - `test-ios` gets a first step, **`Overflowed from the Mac Studio`**, which runs only when the runner job's `test-overflowed` output is `true`. It prints the count and the threshold and writes the warning annotation.
  - Comments only, in the file's header and on `runner`, `test-mac` and `ui-tests`: what overflows and what doesn't. The comments name the threshold as `OVERFLOW_AT` in `scripts/studio-queue`, never as a number, so tuning it changes no workflow.
  - `test-mac`, `ui-tests` and `dead-code-ios` don't otherwise change. `test-mac` and `ui-tests` read the plain `runs-on` and `studio`. `dead-code-ios` stays on `xcode-27`, as it is on main.
- **`.github/workflows/mac-runner.yml`:**
  - The template's script, the "the Mac Studio or GitHub's runner" step, is unchanged byte for byte. Its header says what Pillar adds.
  - A new step after it, "test-ios's runner", sets the outputs `test-runs-on`, `test-studio`, `test-overflowed` and `test-queue` (the count and the threshold). They are GitHub's runner only when three things hold: the template's script chose the Studio, `MAC_CI_RUNNER` isn't `mac`, and the `overflow` input is `true`. Otherwise they copy `runs-on` and `studio`.
  - The workflow gets two new optional inputs, `overflow` and `queue`, which default to empty, and four new outputs. `test-overflowed` is `true` only for an overflow. It is `false` for every other run, including one that `MAC_CI_RUNNER=github`, a bot or a fork sent to GitHub's runner.

**How the queue is counted.** `scripts/studio-queue` lists the repository's workflow runs that are `queued` and those that are `in_progress`. It leaves out its own run (`GITHUB_RUN_ID`) and reads each other run's latest jobs. It counts the jobs whose status is `queued` and whose labels hold the Studio's label, which it reads from `mac-runner.yml`'s `STUDIO_LABEL` line so the label is written in one place. It counts jobs, not runs, because a run reads `in_progress` while one of its jobs runs and another waits. It reads only workflow runs and their jobs, with `actions: read`: no other permission, secret, variable or trigger, and no read of check runs.

**The threshold: 4, `OVERFLOW_AT` in `scripts/studio-queue`, from measured times.** Overflowing pays when the wait it saves is longer than the time GitHub's runner adds.

- `test-ios --no-ui` on the Studio: median 746 s (12.4 min), 610 to 853 s, over the 73 passed Studio `test-ios` jobs of main and pull requests started from 2026-12-28 10:18 to 2026-12-29 07:34 UTC (the jobs API, `started_at` to `completed_at`).
- The same job on GitHub's `xcode-27`: 1,973 s (32.9 min) from a cold cache (run 52227555862, job 161507666852) and 2,027 s (33.8 min) from a warm one (run 52330786130, job 161849149740), both with [0154](0154-test-ios-stops-itself-before-cis-limit-and-each-unit-test-has-an-allowance.md)'s fixes (`docs/ci-speed.md`, 2.1).
- So GitHub's runner adds 2,027 − 746 = 1,281 s, **21.4 minutes** (cold: 1,227 s, 20.5 minutes). That is the break-even: overflowing pays only when the expected wait on the Studio is longer than about 21 minutes.
- The wait each queued job adds: the mean Pillar job on the Studio took 11.9 minutes over the last week (899 jobs, `get_ci` read 2026-12-29 08:43 UTC), on two slots, so **about 5.95 minutes a job ahead**.
- **Sum:** 21.4 / 5.95 = 3.6 jobs. With 3 queued the expected wait is 3 × 5.95 = 17.9 minutes, under the break-even, so `test-ios` stays; with 4 it is 23.8 minutes, over it, so it overflows. From the cold time (20.5 / 5.95 = 3.4) the answer is also 4.
- What the sum leaves out: the time left on the jobs already running, which adds wait and would argue for overflowing sooner; and queued jobs that a newer push to the same pull request cancels (`cancel-in-progress`), which shortens the wait and argues for later. `docs/ci-speed.md`, 2.3, measured about 11.6 minutes of wait per job ahead, but over a day mostly from before [0137](0137-pull-requests-run-no-ui-tests-and-main-runs-them-in-ui-tests.md), when `test-ios` ran 27.9 minutes, so it isn't used here.

PILLAR-332 first set 4 from an estimate of 22 minutes more on GitHub's runner and a 10.3-minute mean job. The measurement lands on the same number. An overflowed job takes about 34 minutes, over the 30 minutes Kyle called unacceptable (PILLAR-D151); the threshold only picks the quicker of two long waits, and PILLAR-346 and PILLAR-352 work on the job's length.

**What never overflows, and why.**

- The UI suites: `ui-tests` in `ci.yml`, `testflight.yml` and `ui-tests.yml` run where `mac-runner.yml`'s template chooses. Their runs are the gate before TestFlight and before a `main-fix` merge, and they are tuned for the Studio's simulator ([0101](0101-ui-tests-stay-on-one-simulator-and-collect-no-diagnostics.md)). `testflight.yml` and `ui-tests.yml` call `mac-runner.yml` with `contents: read` only and pass no input. They make no API call and need no new permission, and neither file changes.
- `test-mac`, added by [0151](0151-the-mac-apps-tests-run-in-an-app-the-script-launches.md) after Kyle's yes was given. His yes and PILLAR-332's criteria name `test-ios` only, so `test-mac` runs where `mac-runner.yml`'s template chooses. Whether it should overflow too, or run on GitHub's runner always (`docs/ci-speed.md`, section 4), needs its own yes.
- `dead-code-ios` already runs on `xcode-27` ([0107](0107-main-skips-macos-jobs-its-pull-request-passed.md)).
- Anything `MAC_CI_RUNNER` decides. `github` still sends everything to GitHub's runner. `mac` sends everything to the Studio, with no overflow. A fork's pull request and a bot's run go to GitHub's runner, as before.
- The new step only ever moves `test-ios` from the Studio to GitHub's runner. A pull request's own copy of `scripts/studio-queue`, which sets the inputs, can't send anything to the Studio.

A pull request whose `test-ios` overflowed doesn't let main's push skip it: `scripts/ci-tested` names `test-ios` only when the pull request ran it on the Studio ([0147](0147-main-skips-the-macos-jobs-after-a-merge-of-cis-own-files.md)), so main runs it again there.

**When the count fails.** If a tool is missing, GitHub refuses, or the answer is something unexpected, `scripts/studio-queue` prints `overflow=false` with the reason and exits 0. If the step itself fails or passes its 2-minute limit, it writes no output and fails neither `changes` nor the run. If `changes` fails, `runner` still runs, with empty inputs. In each case `test-ios` goes where it went before this change, and the runner job's log says why.

**How each overflow is made visible** (Kyle's "enough pain").

- `test-ios`'s step `Overflowed from the Mac Studio` writes a warning annotation, titled "test-ios overflowed to GitHub's runner", with the number of jobs that were waiting and the threshold. The annotation is on the job that overflowed, and it shows in the run's summary and in the pull request's checks. The same line is in the step's log.
- A run that doesn't overflow logs the count too, in `changes`' log and in the runner job's log.
- **The step's name is the mark other tools count.** A collector that reads GitHub's jobs API and no logs, such as `mac/usage/mac-usage` in ky1ejs/homelab for its charts, counts a `test-ios` job as overflowed when it has a step named exactly `Overflowed from the Mac Studio` whose conclusion is `success`. On every other `test-ios` the step is in the job but skipped, with conclusion `skipped`, so a collector must count only steps that ran. Renaming the step is a change to those tools too.
- To count a day's overflowed runs from outside, use the command in PILLAR-332's pull request, which reads that step from the jobs API.

**How to turn it off.** Set the repository variable `MAC_CI_RUNNER` to `mac`. Every trusted run then goes to the Studio with no overflow, and no edit is needed. To change the threshold, change `OVERFLOW_AT`.

**Alternatives.** A health check or wait time in `mac-runner.yml`'s own job would have needed `actions: read` there. A called workflow's job can't have more permission than its caller gives, and `testflight.yml` and `ui-tests.yml` give `contents: read` only, so it would have broken them or changed them. Moving the whole run to GitHub's runner, UI tests included, would have moved the gates that are tuned for the Studio. Moving a job that is already queued is out of scope, and not possible from inside a run. A threshold of 6, which the loop expected, would keep `test-ios` waiting an expected 35.7 minutes, 14 past the break-even.

**Reopen if.**

- `test-ios`'s time on either runner changes (PILLAR-346, PILLAR-352): the break-even and so the threshold change with it. The sum above is the one to redo.
- Runs overflow most of the day, which says the Studio needs more slots or faster jobs rather than a threshold.
- `test-mac` should overflow or move (above).
- The overflow is wanted for other repositories on the Studio, in which case it may belong in ky1ejs/homelab's workflow template rather than in Pillar's step.
