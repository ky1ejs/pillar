# 0137. Pull requests run no UI tests; main runs the whole UI suite in a `ui-tests` job in `ci.yml`

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D122, option A, "Yes: no UI tests on a pull request", answered on 2026-12-27; he wrote no words of his own. The option reads: "test-ios on a pull request runs the build, the unit tests and the Release launch check: about 12 minutes instead of 33. A new ui-tests job runs the whole UI suite on each push to main, one run at a time and always on the newest commit, and on a pull request labelled main-fix. A UI regression is then found after its merge, 23 to 46 minutes later. The loop adds one task for it, after #188 merges, with a decision record that names ci.yml and this change." Where the job lives in the end is his answer to PILLAR-D125, option A, "In the TestFlight workflow, before the upload", answered on 2026-12-27. Task PILLAR-311. This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"). It builds on [0092](0092-one-diff-check-picks-jobs-and-labels.md) and [0052](0052-app-selection-decided-on-linux.md) for when a job runs, and on [0101](0101-ui-tests-stay-on-one-simulator-and-collect-no-diagnostics.md) for how the UI tests run; it supersedes no record.

**Context.** Measured for PILLAR-D122, in the 24 hours to 2026-12-27 12:40 UTC: CI ran 70 times on pull requests and 20 times on main. On the Mac Studio `test-ios` took a median 33.0 minutes, and its 107 UI tests took 20.7 of them. Taking them off pull requests frees up to 24 of the Studio's 48 slot-hours a day (fewer if some of those runs skipped iOS) and adds back at most 8 on main. The Studio's two slots were busy for 94% of those 24 hours, with a Pillar job waiting 87% of that time.

**Choice.** Two changes to **`.github/workflows/ci.yml`**, and none to any other workflow:

- **`test-ios`** runs `scripts/test-ios --no-ui` in its "Build and test" step, on a pull request and on a push to main: the build with the Release build beside it, the unit tests, the Release launch check and the warnings check. Nothing else in the job changes; it stays a required check and still saves the build cache.
- **A new job, `ui-tests`,** runs `scripts/test-ios --ui-only`: the build for testing, the whole UI suite (one retry, 0101's settings) and the warnings check of that build and those tests.
  - It runs only on a push to main, when `changes` selects the `ios` target and `runner` succeeded: `test-ios`'s `needs` and `if`, plus the event. On a pull request it is skipped as a whole job.
  - It runs where `runner` says, with `test-ios`'s "Select Xcode" step, and restores `test-ios`'s build cache with the same key, restore keys and paths. It never saves it.
  - It has a 45-minute limit, against the 20.7-minute median of the UI tests above plus the build and the boot.
  - Its own concurrency group, `ui-tests-main` on a push to main, with `cancel-in-progress: false`, lets one run at a time and never cancels a running one. A newer push waits, and the newest waiting run replaces an older waiting one, so the suite always runs on the newest commit. Any other run gets a group named for its own run ID, so even if GitHub evaluates the group of a job it then skips, that run can't cancel or delay main's.
  - It grants no permission beyond the workflow's `contents: read`, reads no secret or variable, and pins its actions as `test-ios` does.

The sentences of GitHub's documentation ("Workflow syntax for GitHub Actions", `jobs.<job_id>.concurrency`, read on 2026-12-27) the concurrency rests on: "You can use `jobs.<job_id>.concurrency` to ensure that only a single job or workflow using the same concurrency group will run at a time." "When a concurrent job or workflow is queued, if another job or workflow using the same concurrency group in the repository is in progress, the queued job or workflow will be `pending`. By default, any existing `pending` job or workflow in the same concurrency group will be canceled and the new queued job or workflow will take its place." "To also cancel any currently running job or workflow in the same concurrency group, specify `cancel-in-progress: true`." "`single` (default): At most one job or workflow run can be `pending` in the concurrency group." The group's expression may use the `github` context: "Allowed expression contexts: `github`, `inputs`, `vars`, `needs`, `strategy`, and `matrix`."

**For now, in `ci.yml`.** Kyle's answer A to PILLAR-D125 puts the UI suite in the TestFlight workflow, before the upload, so no build reaches TestFlight from a commit whose UI run failed (PILLAR-315), with a small `ui-tests.yml` for a pull request labelled `main-fix` or `ui-tests` (PILLAR-316). Until those land, the `ui-tests` job here is the UI run on main; PILLAR-312 removes it once the TestFlight workflow runs the suite. The run on a `main-fix` pull request that PILLAR-D122's option names is PILLAR-316's, since PILLAR-D125's background found it can't sit in `ci.yml`.

**Reason.** The UI tests are about two thirds of a `test-ios` job, and the Studio's two slots are what every pull request waits for. What still guards a pull request is the build, the 1,044 unit tests, the Release launch check, the warnings check and the author's and reviewer's own runs. The Release launch check stays on the pull request and proves the app starts.

**What it costs.**

- A pull request that breaks a UI test, or the UI path of `scripts/test-ios`, is found on main after it merges, not before: 23 to 46 minutes later, by PILLAR-D122's estimate. Of the last 15 runs that finished the UI suite before this, 1 failed and 2 passed only on a retry, so at 20 merges a day main's UI run would go red about once a day.
- Until the loops' settings name the `ui-tests` check (a later task, PILLAR-317), a red `ui-tests` on main holds no merge. It isn't a required check either: a pull request never runs it.
- On a push to main, `ui-tests` takes a macOS slot beside `test-ios` and `dead-code-ios`.

**Running the UI tests before a merge.** `scripts/test-ios --ui-only`, locally, on a Mac with Xcode.

**Alternatives.** PILLAR-D122's option B kept about ten quick UI tests on every pull request, for one to two minutes more a run; option C left `ci.yml` alone. PILLAR-D125's option B put the suite in its own workflow with TestFlight following it through `workflow_run`, a trigger the loops may not write.

**Reopen if.** The UI suite moves into the TestFlight workflow (PILLAR-315), when PILLAR-312 drops this job (planned); main's UI run goes red often enough that finding regressions after the merge costs more than the slots it frees (proposed); or the Studio gains slots enough that a pull request's wait no longer matters (proposed).
