# 0107. A push to main skips the macOS jobs its pull request already passed on the same tree, and `dead-code-ios` runs on GitHub's runner

- **Date:** 2026-12-26
- **Source:** The yes given in an agent session on the Mac Studio on 2026-12-26. The session offered "say yes to the `ci.yml` edit for option 1 and I'll open it", where option 1 read "Cut slot work first. No hardware change. Skipping repeated main merges frees 17.4% of Pillar's slot time, and moving `dead-code-ios` to GitHub's runner about 10%". Its user answered "Yes". AGENTS.md asks for Kyle's yes to a workflow edit: this record takes that answer as his, and his merge of the pull request confirms it.
- **Source of the limit:** Kyle's yes at the agent loop's intake on 2026-12-27, to the question whether the goal should also raise `test-ios`'s limit: "Yes, raise it to 60 in #188".
- **Supersedes, in part:**
  - 0092: a push to main running every job of a target its change selects. `test-ios` and `dead-code-ios` are now also skipped when the merged pull request already passed them on the same tree.
  - 0050: `dead-code-ios` running where `mac-runner.yml`'s runner job chooses. It now always runs on GitHub's `xcode-27` runner. `test-ios` is unchanged.

**Context.** The Mac Studio has two CI slots, Apple's limit of two macOS VMs on one Mac, and the app's jobs fill them. Over the 24 hours to 14:00 UTC on 26 December 2026, the Studio's diagnostics show both slots busy 74% of the time and a Pillar job waiting in 71% of the samples, with a 90th-percentile wait of 53 minutes. Pull request 180 measured that the slots' VM is too small to shorten `test-ios` by running its UI tests in parallel. What is left is to give the slots less to do.

- **Merges repeat a run.** GitHub tests a pull request on a merge of its head into its base, and the push that merges it tests the merge again. Of CI's 300 runs from 20 to 26 December, 64 were pushes to main, each the merge of one pull request, and each ran `test-ios` again. In 51 of them the pull request's last passing run had tested that very merge: its checkout log reads "Merge" the same head "into" the same base. Those 51 second runs took 12.0 hours.
- **`dead-code-ios` waits for a slot it barely uses.** On the Studio it ran for a median 2.3 minutes, after waiting a median 10.6 minutes for a slot, and 32.5 minutes at the 90th percentile (42 runs of 25 and 26 December). It builds and scans, and boots no simulator. On GitHub's `xcode-27` runner, where it ran until 0050, it took a median 6.0 minutes (5.0 to 6.9, 10 runs of 15 to 18 December) and waited 4 seconds.

**Choice.**

- **`scripts/ci-tested` names the macOS jobs a push need not run again.** `ci.yml`'s `changes` job runs it on a push, and `test-ios` and `dead-code-ios` are each skipped when it names them. It names a job only when all of this holds:
  - the pushed commit is a merge of two commits whose first parent is the commit before the push: one pull request, merged with a merge commit;
  - a run of `ci.yml` for the pull request's head commit tested a commit whose tree is the pushed commit's tree. GitHub records the commit a run tested as the one it read `mac-runner.yml` from (`referenced_workflows`), and that commit's tree is read from GitHub;
  - in the newest such run, the job's last attempt succeeded.
- **`ui-tests` is never skipped this way.** It came with 0137, after this record was first written: it runs `scripts/test-ios --ui-only` on a push to main only, and no pull request's run takes it, so no run of a pull request can stand in for main's. Its `if` keeps 0137's clauses, with no `-tested` one, and `scripts/ci-tested` never names it. `test-ios`'s skip still holds after 0137, since a pull request's `test-ios` and main's both run `scripts/test-ios --no-ui`, the same steps. A job gets a skip only where that is true.
- **It never names a job for a merge that changes `.xcode-version`, `ios/Package.resolved` or `ios/project.yml`,** the key of `test-ios`'s build cache: a pull request reads main's cache and saves none main reads (0048, 0051), so only main's run saves the new key. Nor for one that changes a workflow, `scripts/ci-changed` or `scripts/ci-tested`: after a change to what CI runs, main's own run shows what it now does.
- **It fails open.** A squash or rebase merge, a push of several commits, a run or commit GitHub doesn't return, a job that failed, was cancelled or never ran, or the script failing: each names nothing, and the jobs run. In `ci.yml` a job is skipped only when `changes` succeeded and said exactly `true`, as for the targets (0052).
- **`CI_ALWAYS_TEST_MAIN` turns it off.** With that repository variable set to `true`, every push to main runs its jobs again. "Re-run all jobs" on a run of main then runs the ones it skipped.
- **`dead-code-ios` runs on GitHub's `xcode-27` runner for every run,** with a 30-minute limit. It no longer needs the `runner` job, and always selects the Xcode release in `.xcode-version`.
- **`test-ios`'s limit goes from 45 to 60 minutes.** Of 22 `test-ios` runs on the Mac Studio from 26 December 19:40 to 27 December 02:08 UTC, 12 clean passes took 30.8 to 43.9 minutes (median 33.0). Three runs with a failed or retried UI test took 42.9, 44.0 and 44.4 minutes, each with a 602-second wait for diagnostics that pull request 180 has since removed. One was stopped by the limit at 45.4 minutes (job 160869848326, "The job has exceeded the maximum execution time of 45m0s"). A clean pass now comes within two minutes of the limit. A run stopped there is thrown away and run again from the start, which holds one of the Studio's two slots for longer than letting it finish would have. A hung run, as in 0048, still ends at the limit.

These are the edits to `ci.yml` the yeses cover: the `changes` job gains `actions: read`, the outputs `test-ios-tested` and `dead-code-ios-tested` and the step that runs `scripts/ci-tested` on a push; the `if` of `test-ios` and of `dead-code-ios` gains the skip; `dead-code-ios` loses `needs: runner`, runs on `xcode-27`, selects Xcode on every run and gets `timeout-minutes: 30`; `test-ios`'s `timeout-minutes` goes from 45 to 60, with the comment above it left as it was; the comments beside the skip and at the top of the file say so, the comment above the `runner` job names only `test-ios` and `ui-tests` as running where it chooses, and the comment above `ui-tests` says it is never skipped this way. No other workflow is edited. `mac-runner.yml`'s header still says `dead-code-ios` runs on its output, which is no longer true: that file is outside the yes.

**Checked before any run of CI.**

- **On the 64 merges.** `scripts/ci-tested`, run against GitHub for each of those pushes, named `test-ios` for 48 of them: 11.3 of the 67.9 hours of the app's jobs that finished on the Studio in the sample, 16.7%. It named nothing for the 13 merges whose pull request had last been tested on an older base, and nothing for 3 whose pull request had tested the same merge but which changed the cache's key or CI. It named no job for a merge whose log shows another base.
- **One merge by hand.** Pull request 176 merged as `01a7f69`. Its last run, 51886888648, tested commit `9b6b919`, whose tree GitHub gives as `0d7d1744`, the tree of `01a7f69`.
- **`scripts/test-ci-tested`** runs the script on a throwaway repository against a stand-in for `gh`: each case above, and that nothing is asked of GitHub where the commit alone decides. Each of ten changes that would make the script skip more, made one at a time, fails it.

What no test shows is the skip on a real push, since a pull request's run never takes that step. The merge of the pull request that adds this changes `ci.yml`, so it skips nothing itself. The first merge after it is the first real use.

**Reason.** A job that passed on a tree tells nothing new by passing on it again an hour later, and each `test-ios` holds one of two slots for about 25 minutes while other pull requests wait. `dead-code-ios` needs none of what the Studio offers over GitHub's runner. There it starts at once, and it is not a required check, so its longer run holds nothing up.

**What it gives up.**

- A second sample of the same tree. A test that fails only now and then shows that on pull requests alone.
- The engineering rules have a push to the default branch run every target (`any-tech.md`, CI), so that a break a pull request's narrowed run let through shows on the next merge. 0092 already narrowed a push to the targets its change selects. This narrows it further only where the pull request ran the same job on the same tree, so the run it skips could not have shown more.
- `dead-code-ios` takes about 6 minutes where it took 2.3, on a runner with 3 cores.
- A `test-ios` run that hangs holds its slot for 60 minutes, not 45.

**Limits.**

- The script reads the tested commit from `referenced_workflows`, which a run has only because `ci.yml` calls `mac-runner.yml`. Without that call it names nothing.
- GitHub keeps a pull request's merge commit readable after the merge today. If it stops, the script names nothing.
- The 6-minute figure for `dead-code-ios` is ten days old, and the app has grown since. The pull request's own run shows today's.

**Alternatives.**

- Requiring branches to be up to date before merging, and no run on main: every merge behind main would need an update, a new run and a new approval (docs/approvals.md).
- A merge queue: its `merge_group` runs are not among the events the Studio trusts, so they would go to GitHub's runner, where `test-ios` takes three times as long.
- Comparing times, not trees: a run that started after the previous merge landed tested this merge. On the 63 merges where both could be worked out it agreed with the logs every time, but it is an inference where the tree is the fact.
- Having the pull request's run publish the tree it tested as an artifact: the push would then trust a file the pull request wrote.
- Scanning for dead code in `test-ios`'s own Release build (0046's "Reopen if"): it frees the same slot time with no second runner, and couples two checks in one job.

**Reopen if.** (proposed) A break reaches main that a second run on the merged tree would have caught, GitHub stops returning the tested commit, `dead-code-ios` on GitHub's runner becomes slow enough to hold merges up, or the Studio gains slots.
