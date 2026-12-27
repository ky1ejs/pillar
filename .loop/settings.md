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

## Repo

- Repo: ky1ejs/pillar, public [inferred: git]
- Agent guidance: AGENTS.md at the repo root, written by the first task [given: FOUNDING.md defaults]
- Build and test, service: `nix shell nixpkgs#go -c scripts/test-service` (go build, go vet, go test -race) [given: FOUNDING.md; answered: Go through nix shell]
- Build and test, app: `scripts/test-ios` (xcodegen, then xcodebuild test) [given: FOUNDING.md]
- Build and test, Mac app and modules: `scripts/test-mac` (arrives with PILLAR-270) and `scripts/test-modules` (arrives with PILLAR-263); neither exists until those tasks merge [given: decisions 0126 and 0128, PILLAR-262 task]
- Other checks: `scripts/test-scripts` (runs `node --test .github/scripts/review-gate.test.cjs` and the LFS check, among others); `bash scripts/engineering/check-actions-pinned.sh`; `bash scripts/engineering/check-apple-project.sh` [inferred: workflows]
- Merge method: merge commits (`gh pr merge <n> --merge --match-head-commit <sha>`) [given: FOUNDING.md defaults]
- Approvals: main needs one approval after the latest push and a passing `review-gate` status. The review gate (`review-gate.yml`, `.github/scripts/review-gate.cjs`, decision 0028) passes a pull request whose every push came from an admin's account, Kyle's and so the loop's, and kylejs-bot then approves it. When the gate stays pending on the loop's pull request, follow "When it doesn't pass" in docs/approvals.md; if that doesn't clear it, raise a decision [given: docs/approvals.md]
- Reverts when main breaks: no, ask [given]
- Worktrees: beside the main checkout, prefix `loop-`; branch `loop/<goal>/pillar-<n>` [default; Orca guide for the branch's ending]
- PR media: `loop-media` branch, fixture mail only [given]
- CI: required checks test-scripts, test-service, test-ios, build-image, actions-pinned, apple-project, review-gate (from the GitHub Actions app). Branches needn't be up to date with main. `publish-image` runs cancelled after quick merges are expected, not a red main [given; ruleset read 2026-12-13]
- Ask first: adding a dependency beyond the approved list (GRDB, GoogleSignIn-iOS, Bugger 2.1.0, XcodeGen, modernc.org/sqlite); changing OAuth scopes; changing the egress list beyond Google, APNs and orca-api.fly.dev; any change to the deploy workflow or sandbox config; anything in the homelab repo [given: FOUNDING.md decision 5; answered]
- Never: write `.github/workflows/review-gate.yml` or `pr-events.yml`; write any other workflow without Kyle's yes recorded in a decision record that names the workflow and the change (decision 0128 is one); sign in to a real account; touch the NAS; put real mail, tokens or addresses in the repo, PRs or media [given; workflow part changed to match AGENTS.md: PILLAR-D108 point 8, decision 0128]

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
