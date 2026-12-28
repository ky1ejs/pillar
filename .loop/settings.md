# Loop settings for ky1ejs/pillar

Repo-wide settings for the agent loop. Each value carries its source in square brackets. A harness setting that would only repeat the agent loop's default is left out, so a later change to the default reaches this repo. An intake copies the lines here into the run's locked `GOAL.md`, so a change here reaches a running goal only when Kyle makes the same edit to its `GOAL.md`.

## Harness settings

- main-branch: main [inferred: git]
- merging-deploys: yes [given: FOUNDING.md decision 5]
- may-merge-deploys: yes [given: FOUNDING.md decision 5, "merging deploys automatically"]
- deny: `app-store[[:space:]]+register-device` [given: FOUNDING.md decision 5, registering devices is blocked]
- deny: `homelab[[:space:]]+deploy` [given: FOUNDING.md decision 5, the NAS is Kyle's]
- deny: `docker[[:space:]].*(-H|--host|--context)[[:space:]=]` [given: FOUNDING.md decision 5, no docker against the NAS]
- deny: `docker[[:space:]].*-H[^[:space:]]` [given: FOUNDING.md decision 5, no docker against the NAS; joined `-H` value]
- deny: `docker[[:space:]]+(-[^[:space:]]+[[:space:]]+)*-c([[:space:]=]|[^[:space:]-])` [given: FOUNDING.md decision 5, no docker against the NAS; short `-c` context flag before the subcommand]
- deny: `DOCKER_(HOST|CONTEXT)=` [given: FOUNDING.md decision 5, no docker against the NAS; environment form]
- deny: `docker[[:space:]]+context[[:space:]]+use` [given: FOUNDING.md decision 5, no docker against the NAS; switching context]
- gate-main-check: ui-tests [given: PILLAR-D124 A, 2026-12-27, PILLAR-317; it holds merges only while the failed run's check is on main's newest commit, so "When the UI tests are red on main" also has a loop read the run itself; a running goal gets this line only when Kyle adds it to that run's GOAL.md]

## Repo

- Repo: ky1ejs/pillar, public [inferred: git]
- Agent guidance: AGENTS.md at the repo root, written by the first task [given: FOUNDING.md defaults]
- Build and test, service: `nix shell nixpkgs#go -c scripts/test-service` (go build, go vet, go test -race) [given: FOUNDING.md; answered: Go through nix shell]
- Build and test, app: `scripts/test-ios` (xcodegen, then xcodebuild test) [given: FOUNDING.md]
- Build and test, Mac app and modules: `scripts/test-mac` (arrives with PILLAR-270) and `scripts/test-modules` (arrives with PILLAR-263); neither exists until those tasks merge [given: decisions 0126 and 0128, PILLAR-262 task]
- Other checks: `scripts/test-scripts` (runs `node --test .github/scripts/review-gate.test.cjs` and the LFS check, among others); `bash scripts/engineering/check-actions-pinned.sh`; `bash scripts/engineering/check-apple-project.sh` [inferred: workflows]
- Merge method: merge commits (`gh pr merge <n> --merge --match-head-commit <sha>`) [given: FOUNDING.md defaults]
- Approvals: main needs one approval after the latest push and a passing `review-gate` status. The review gate (`review-gate.yml`, `.github/scripts/review-gate.cjs`, decision 0028) passes a pull request whose every push came from an admin's account, Kyle's and so the loop's, and kylejs-bot then approves it. When the gate stays pending on the loop's pull request, follow "When it doesn't pass" in docs/approvals.md; if that doesn't clear it, raise a decision [given: docs/approvals.md]
- Reverts when main breaks: yes, for a red `ui-tests` run on main, as "When the UI tests are red on main" says; no, ask, for anything else [given: PILLAR-D124 A, 2026-12-27, "Revert first"; "no, ask" for the rest as given before]
- Worktrees: beside the main checkout, prefix `loop-`; branch `loop/<goal>/pillar-<n>` [default; Orca guide for the branch's ending]
- PR media: `loop-media` branch, fixture mail only [given]
- CI: required checks test-scripts, test-service, test-ios, build-image, actions-pinned, apple-project, review-gate (from the GitHub Actions app). Branches needn't be up to date with main. Cancelled runs that are expected on main, not a red main: `publish-image` after quick merges [given; ruleset read 2026-12-13], and `ui-tests`, in either workflow below, when a newer push to main replaced it, whose commit then gets its UI result from the run that replaced it [given: PILLAR-305, from the cold review of #218 (review 6521826368); seen on 11c58e1 and 211559e, CI runs 52151063815 and 52154704152, read 2026-12-28]
- CI, UI tests: none is a required check, and they run in three places, each a job named `ui-tests`: in `testflight.yml` on main, before `upload`, on each run whose `decide` job releases; in `ci.yml` on a push to main that selects the app but starts no TestFlight run, such as one to `scripts/test-ios` alone; and in `ui-tests.yml` on a pull request while it carries the `main-fix` or `ui-tests` label. A pull request's `test-ios` runs `scripts/test-ios --no-ui`, so it runs none [decisions 0137, 0138, 0139, 0144, 0146 (pull request #237)]
- Ask first: adding a dependency beyond the approved list (GRDB, GoogleSignIn-iOS, Bugger 2.1.0, XcodeGen, modernc.org/sqlite); changing OAuth scopes; changing the egress list beyond Google, APNs and orca-api.fly.dev; any change to the deploy workflow or sandbox config; anything in the homelab repo [given: FOUNDING.md decision 5; answered]
- Never: write `.github/workflows/review-gate.yml` or `pr-events.yml`; write any other workflow without Kyle's yes recorded in a decision record that names the workflow and the change (decision 0128 is one); sign in to a real account; touch the NAS; put real mail, tokens or addresses in the repo, PRs or media [given; workflow part changed to match AGENTS.md: PILLAR-D108 point 8, decision 0128]

## When the UI tests are red on main

Kyle's rule is revert first. The parent of the loop that finds the UI run red on main follows these steps in this order [given: PILLAR-D124 A, 2026-12-27]. They describe main once pull request #237 is in.

When to read it: every parent makes step 1's read each time LOOP.md's "Watching main" checks main (at the start of each round and after each merge), and again just before each merge, and a parent waiting on a red main learns it is green again from the same read. The merge gate and `loop-status.sh` read only the checks on main's newest commit: they catch a red UI run only while its check is there (step 3), and pass main once a newer commit is on top. The parent's read catches the rest, and a red result there is a red main whatever the gate prints [LOOP.md: Watching main; harness lib.sh `al_main_check_runs`, called with main's newest commit only; PILLAR-317, from the cold review of #238 (review 6524669745)].

1. Where to read it. The UI run for a commit of main is a check named `ui-tests`, from the TestFlight workflow or from `ci.yml`, and main's latest commit often has none: it runs only when the app changed, and in the TestFlight workflow at most once an hour. So read back along main, one commit at a time, not only its latest commit [given: PILLAR-D124 A; decisions 0144, 0146]:
   - After `git fetch origin main`, take main's commits newest first (`git log --first-parent --format=%H origin/main`), and read each one's UI checks with `gh api "repos/ky1ejs/pillar/commits/<sha>/check-runs?check_name=ui-tests" --jq '.check_runs[] | [.status, .conclusion, .completed_at, .details_url] | @tsv'`. Stop at the first commit with one that ended `success`, `failure` or `timed_out`; if it has several, the one with the newest `completed_at` counts. Its `details_url` names its run, and `gh run view <run> -R ky1ejs/pillar --json workflowName` its workflow. This takes one call per merge since that run, however many hourly runs held after it: a scheduled run tests main's newest commit, so its check lands on a commit already in the list [read 2026-12-28: 79785a5 and df07318 each `success` from `ci.yml` (runs 52191532264, 52177447396); 34baec1 `ci.yml`'s `cancelled` and TestFlight's `success` (run 52175574563)].
   - Pass over a commit whose `ui-tests` checks are all `skipped` or `cancelled`, or that has none: a held push, a replaced one, or a TestFlight run cancelled while it waited, which has no jobs and so leaves no check [run 52151063876 on 11c58e1, read 2026-12-28: TestFlight `cancelled`, no jobs; the commit carries only `ci.yml`'s `cancelled` `ui-tests`]. A `queued` or `in_progress` one is no result yet: pass over it, and read again at the next check.
   - If 100 commits go by with no result, stop reading and raise a decision: no UI run has ended on main in that time, and a loop can't tell main's UI state [PILLAR-317].
2. What it says [decisions 0139, 0146; `scripts/testflight-decide` on #237]:
   - Passed: that `ui-tests` ended `success`. Only this says the UI suite passed for its commit and the merges before it.
   - Red: it ended `failure` or `timed_out`. In the TestFlight workflow `upload` is then skipped, so nothing uploads and the hour doesn't start again.
   - Neither: `skipped` or `cancelled`. A held push, inside the hour after an upload, gets a TestFlight run that ends in seconds with `ui-tests` skipped, and `ci.yml`'s skipped too; the hourly run (every 15 minutes) releases it once the hour is up. A cancelled one was replaced by a newer push. Wait for the run that covers it; never call it passed.
   - The hourly run never runs the suite again on an app that went red: only a push to main that changes the app, or a run by hand, does.
3. Main is red from then, whatever the merge gate says: no pull request merges but the `main-fix` one (LOOP.md: Watching main). The gate sees the failure only while the red run's check is on main's newest commit (`gate-main-check` above): a commit merged during the run, or after it, carries no UI check, and the gate then calls main green. Several `ui-tests` checks can share a commit, one from each workflow: the gate counts each one, drops a cancelled one only when one of the same name ended later on that commit as success, neutral or skipped, and keeps a failure red even when a later one passed [harness lib.sh `al_main_check_runs`, merge-gate.sh; 34baec1 carries CI's cancelled `ui-tests` and TestFlight's passed one; 4a96306 and df07318 merged during that run, read 2026-12-28].
4. One fixer. Before a loop creates a `main-fix` task, it lists the workspace's open tasks (`TODO`, `IN_PROGRESS`, `IN_REVIEW`) with the `main-fix` label. If there is one, it creates none and waits, as for any red main [given: PILLAR-D124 A, "the first loop that sees the red run"; PILLAR-317].
5. The flaky check. The last green commit is the first one past the red commit, going on down step 1's read, with a `ui-tests` that ended `success`, normally the last successful upload's. The fixer runs `scripts/test-ios --ui-only` at that commit, in a worktree of its own and on a simulator of its own; it runs the whole UI suite with one retry, as CI does. If the tests that failed on main fail there too, the test is flaky: nothing is reverted. The fixer skips those tests in a `main-fix` pull request, and creates a task to find the cause, with the tests and their output. Skipping a test weakens a check, which needs Kyle's yes (LOOP.md: Hard stops), so that pull request quotes PILLAR-D124 A as his yes and names the task it created [given: PILLAR-D124 A; PILLAR-317, from the cold review of #238].
6. The revert. Otherwise the fixer finds the merge that broke them among main's merges after that green commit, up to the red run's commit (`git log --first-parent --merges <green>..<red>`), by running `scripts/test-ios --ui-only` at each, oldest first: the first where they fail is the one. It reverts that merge (`git revert -m 1 <merge>`) in a `main-fix` pull request [given: PILLAR-D124 A; decision 0146, a red run covers every merge since the last release that passed].
   - The pull request carries the `main-fix` label, so `ui-tests.yml` runs the UI suite on it. Add it once and not `ui-tests` as well: the second label cancels the first run, and a cancelled `ui-tests` on the head refuses the merge [decision 0138; merge-gate.sh refuses any check on the PR that isn't success, neutral or skipped].
   - Before it merges, its head shows `ui-tests` ended `success` in the "UI tests" workflow. `ci.yml`'s `ui-tests`, always skipped on a pull request, doesn't count. The gate checks this itself only when the red check is on main's newest commit; otherwise the parent checks it [merge-gate.sh `passed_on_pr`, success only; pull request #220, read 2026-12-28: `ui-tests` cancelled on c3fa0e7 when a push replaced its labelled run, then success on c27b957 in run 52136261105, beside `ci.yml`'s skipped one].
   - The revert's push to main releases at once, since the hour counts from the last successful upload and a red run uploaded nothing; main is green again when that run's `ui-tests` ends `success`. A revert that changes neither `ios/**` nor `.xcode-version` gets its UI run in `ci.yml` instead. If the same check is red again after it merges, LOOP.md's "Watching main" step 5 applies [decision 0146].
   - If the failed tests pass at every merge up to and at the red commit, the failure doesn't show off CI, and there is nothing to revert: the fixer re-runs the red run's failed jobs once (`gh run rerun <run> -R ky1ejs/pillar --failed`, the one Actions write the hard stops allow). If that passes, the test is flaky, as in step 5; if it fails again, the fixer raises a decision with both runs [LOOP.md: Hard stops; PILLAR-317, from the cold review of #238].
7. Back to its author. The fixer comments on the reverted change's task with the failing tests and their output, and sets it ready again (`TODO`, without `blocked`). If the merge has no task, the fixer creates one in the goal's project with the reverted pull request, the failing tests and their output. Either way its comment says that the pull request that lands the change again carries the `ui-tests` label, so the UI suite runs on it before it merges [given: PILLAR-D124 A; decision 0138; Orca guide, "Statuses"; PILLAR-317, from the cold review of #238: #227 and #212 name no task].

## Tracker

- Tool: Orca, guide `trackers/orca.md` [given: FOUNDING.md decision 2]
- Labels: goal, needs-human, loop-read, follow-up, main-fix, loop-owned, blocked, size:small, size:large, sweep, sweep-area, replan. Intake looks up their IDs with `list_labels` and writes them into the run's GOAL.md; they are not kept in this public file [inferred: list_labels; answered: PILLAR-119 intake, 2026-12-19]
- Who decides: Kyle. Intake looks up his Orca user ID with `list_workspace_members` and writes it into the run's GOAL.md [default]
- Assign tasks to: nobody; the loop writes as Kyle, so use the `loop-owned` label [given: FOUNDING.md decision 2]
- Statuses, loop state, comments, decisions: as the Orca guide says (log in comments, loop state in task metadata, decisions as decision records where Orca has them) [default; answered: PILLAR-119 intake, 2026-12-19]
- Status command: Orca `list_tasks` with the project ID, `summary: true` and a limit above the goal's task count; `harness/loop-status.sh` [default; answered: PILLAR-119 intake, 2026-12-19]

## Models

- Fast tier: sonnet [default]
- Strong tier, and every review: opus [default]

## Limits

- Parallel tasks: 3; failures per task: 3; full reviews per task: 3; turns: 200 [given: FOUNDING.md defaults]

## Reaching the human

- A Claude app push: one per round that raises decisions, one when the run stops [answered 2026-12-11]
