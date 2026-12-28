# 0147. A push to main skips the macOS jobs its pull request passed after a merge of CI's own files too, but not after a change to the build cache's key in `ci.yml`

- **Date:** 2026-12-28
- **Source:** Kyle's answer to PILLAR-D146, answer A, on 2026-12-28: "Yes: skip then too", after he said in the session: "We also seem to have dupe test runs of UI tests and unit tests on main if you check recent runs". Task PILLAR-351. No workflow changes: only `scripts/ci-tested`, its test and this record.
- **Supersedes, in part:** [0107](0107-main-skips-macos-jobs-its-pull-request-passed.md), its rule that `scripts/ci-tested` never names a job for a merge that changes a workflow, `scripts/ci-changed` or `scripts/ci-tested` (and `scripts/ci-targets`, which 0144 added to the list). The rest of 0107 stands, its rule for `.xcode-version`, `ios/Package.resolved` and `ios/project.yml` included.

**Context.** 0107 kept main running `test-ios` and `dead-code-ios` after any merge that changed CI's own files, "after a change to what CI runs, main's own run shows what it now does". The merges of #233 (`79785a5`) and #227 (`df07318`) were of that kind, and each took about 12 minutes of a Mac Studio slot for `test-ios` on main. The question that rule left open is whether main's run of those two jobs checks anything about CI's files that the pull request's run on the same tree did not.

Two facts settle most of it:

- **A pull request's run reads its workflows and scripts from the commit it tests.** GitHub runs `ci.yml` on a pull request from the merge commit `refs/pull/N/merge`, and `uses: ./.github/workflows/mac-runner.yml` and every `scripts/` call come from the same checkout. When that commit has the pushed commit's tree, which is the only case `scripts/ci-tested` names a job for, the pull request ran the very same `test-ios` and `dead-code-ios` that main would.
- **Neither job runs anything that only a push runs.** No step of `test-ios` or `dead-code-ios` has an `if` on the event; `test-ios` runs `scripts/test-ios --no-ui` on both (0137), `dead-code-ios` runs `scripts/dead-code ios`. Neither calls `scripts/ci-changed`, `ci-targets`, `ci-tested` or `ci-ui-tests`. The push-only steps live in the `changes` job and the `ui-tests` job, and those run on main whether `test-ios` and `dead-code-ios` are skipped or not.

**Each kind of change to CI's files.** "The pull request's run" is its run on the tree that merged; "lost" is whether skipping `test-ios` and `dead-code-ios` on main loses a check of the change.

| Change | The pull request's run exercised | Only main's run exercises | Lost |
|---|---|---|---|
| `ci.yml`: the steps, runner, limits and `if` of `test-ios` and `dead-code-ios` | The same file, the same steps, on the same tree | Nothing: no step of either job depends on the event | No |
| `ci.yml`: the build cache's key, restore keys, cached paths, or the cache action's pins | The restore; its save goes to the pull request's ref, which main and other pull requests never read (0048, 0051) | The save of the cache other pull requests read, under the new key or paths | Not a check, but the save: **kept in the list** (below) |
| `ci.yml`: the `changes` job's push-only steps (`scripts/ci-tested`, `scripts/ci-ui-tests`), the `-tested` clauses, the `ui-tests` job | Not run: they run on a push only | All of them, in `changes` and `ui-tests`, which run on main however `test-ios` ends | No: `test-ios` and `dead-code-ios` run none of them. The old list never guarded them either: `ci.yml` reads the script's answer, so a `ci.yml` that misreads it is not stopped by a list inside the script |
| `ci.yml`: the other jobs (`test-service`, `dead-code-service`, `build-image`) | Themselves, as their target selects them | `build-image` doesn't run on main; the others run as their target selects them | No: `scripts/ci-tested` never names them |
| `mac-runner.yml` | Its `pull_request` branch, which chose the runner `test-ios` ran on | Its `push` branch, in main's `runner` job, which runs on every push for `ui-tests`; `testflight.yml` calls it too | No: the job still runs on main; only `test-ios` doesn't consume its output |
| Any other workflow (`testflight.yml`, `ui-tests.yml`, `image.yml`, `scripts.yml`, `engineering-checks.yml`, `pr-labels.yml`, the gates) | Whatever its own triggers ran | Whatever its own push triggers run, on main, unaffected by this | No: `test-ios` and `dead-code-ios` exercise none of them |
| `scripts/ci-changed`, `scripts/ci-targets` | Their `pull_request` path in `changes`, which selects every target when either changed (0144), so the pull request ran `test-ios`; their tests in `scripts/test-scripts` | Their `push` path, in main's `changes` job, which runs on every push | No: neither job runs them |
| `scripts/ci-ui-tests` (never in the list) | Its tests in `scripts/test-scripts` | Itself, in main's `changes` job | No |
| `scripts/ci-tested` | Its tests in `scripts/test-scripts` | Itself, main's (the merged) copy, in main's `changes` job, deciding its own merge | No: neither job runs it. The list is read by the merged copy itself, so it never guarded the merge of a copy that drops or breaks the check, only of one that keeps it and breaks something else. See "What it gives up" |

**Choice.**

- **`scripts/ci-tested` no longer refuses a skip because a merge changed a workflow or one of CI's scripts.** `NEVER_SKIP` keeps `.xcode-version`, `ios/Package.resolved` and `ios/project.yml` alone, the files of the cache's key, for 0107's reason.
- **It still refuses one when the merge changes a line of `ci.yml` that makes the build cache's key or says what it holds.** That is the one kind of CI change after which main's run does something the pull request's could not: save the cache that later pull requests restore, which only a run on main saves. It is the same reason the three key files stay, and `ci.yml` writes the rest of that key. So the script compares, in `ci.yml` before and after the merge, the lines that aren't comments and match `actions/cache`, `hashFiles(`, `ios/build/`, `key:` or `restore-keys:`, which today are the cache steps' key and restore keys, their cached paths and the action's pins in `test-ios` and `ui-tests`. Any difference, or a `ci.yml` added or removed, names no job. A changed `if` of a cache step, or a comment, doesn't count: neither changes the key or what is cached.
- **The rest is unchanged:** it still names nothing when the trees differ (main moved on after the pull request's last run), when the pull request's run didn't pass the job, for a squash, rebase or several-commit push, when GitHub doesn't answer, or with `CI_ALWAYS_TEST_MAIN` set to `true`.

**Checked.**

- **`scripts/test-ci-tested`** now holds: a merge that changes only `ci.yml` and `scripts/ci-targets` is skipped; so is one that changes each of `ci.yml`, `mac-runner.yml`, `testflight.yml`, `scripts/ci-changed`, `scripts/ci-targets`, `scripts/ci-tested` and `scripts/ci-ui-tests`, one with the app and all of them, one that changes when `ci.yml`'s cache step runs, a comment naming `ios/build/` or another step, and one of the files #227 changed; a merge that changes `ios/project.yml`, `ios/Package.resolved` or `.xcode-version`, or `ci.yml`'s cache key, restore keys, cached paths or cache action pin, or removes `ci.yml`, isn't, and asks GitHub nothing. Every case it held before still holds.
- **On the three real merges,** run by hand as the test calls it (`GITHUB_REPOSITORY=ky1ejs/pillar scripts/ci-tested BASE HEAD`, with read-only `gh`):
  - #233 (`df07318`..`79785a5`), which changed `ci.yml`, `scripts/ci-changed`, `scripts/ci-targets`, `scripts/ci-tested` and `scripts/ci-ui-tests`: names `test-ios` and `dead-code-ios`, both passed on this tree in run 52183467523. The old copy refused it for changing what CI runs.
  - #227 (`4a96306`..`df07318`), which changed `ci.yml` (when the cache steps run, not their key), `testflight.yml` and `ui-tests.yml`: names nothing, because no run of its head `2d01624` tested the tree that merged; main had moved on. Its files no longer stop a skip, and the test's copy of its change on one tree is skipped.
  - #224 (`79785a5`..`33e71a5`), which changed `ios/project.yml`: names nothing, "the merge changes the build cache's key".

What no test shows is the skip on a real push of CI's files: the merge of the pull request that adds this changes `scripts/ci-tested` and nothing of the cache, so it is the first real use if its run tested the tree that merges.

**Reason.** Main's run of `test-ios` and `dead-code-ios` after a merge of CI's files repeated what the pull request's run had done on the same tree. What only a push runs runs anyway, in other jobs, and shows in main's run whatever these two do. The one thing main's run of `test-ios` adds after such a merge is the cache save, which is why its lines stay.

**What it gives up.**

- **A broken `scripts/ci-tested` judges its own merge.** A new copy that names a job it shouldn't would skip `test-ios` on the merge that brings it, as on every merge after. The old list held that back for one merge, and only for a copy that kept the list working: a copy that broke the list itself skipped anyway. Its tests in `scripts/test-scripts` run on the pull request; `CI_ALWAYS_TEST_MAIN` turns the skip off once it's seen.
- **A change to `mac-runner.yml`'s push branch** shows on main in the `runner` job's log and in the next job that runs where it chooses (`ui-tests`, or the next `test-ios`), not in a `test-ios` of the same push.
- **A change to when a cache step runs** (its `if`), unlike one to its key, doesn't hold back the skip. If it makes main save a cache it didn't before, the first save waits for the next push that runs `test-ios`. That costs time, never a result (0048).
- **The engineering rules' "pushes to the default branch run every target"** (`any-tech.md`, CI) was narrowed by 0092 and 0107. This narrows main's repeat further, only where the pull request ran the same job on the same tree. The rule that changes to CI run every target still holds for the pull request: `scripts/ci-targets` selects every target when `scripts/ci-changed` or itself changes, and that is the run main's skip relies on.

**Alternatives.**

- Keep `scripts/ci-tested` in the list, as `scripts/ci-targets` selects every target when it changes: #233 changed it, and would still have run `test-ios` on main, against the task's evidence; and the list, read by the copy it is meant to guard, protects only a copy that keeps it.
- Keep all of `ci.yml` in the list: #227's change, to when the cache steps run, would still run `test-ios` on main for a check the pull request's run already made.
- Keep the whole `.github/workflows` folder: the other workflows' changes aren't exercised by these two jobs at all.

**Reopen if.** (proposed) A break in CI's files reaches main that a second `test-ios` or `dead-code-ios` on the merged tree would have caught; a step of either job comes to depend on the event; or `ci.yml` writes the cache's key in a form the four patterns don't match.
