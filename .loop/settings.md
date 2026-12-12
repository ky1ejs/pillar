# Loop settings for ky1ejs/pillar

Repo-wide settings for the agent loop. Each value carries its source in square brackets.

## Harness settings

- main-branch: main [inferred: git]
- branch-prefix: loop/ [default]
- worktree-prefix: loop- [default]
- media-branch: loop-media [default; FOUNDING.md defaults]
- merging-deploys: yes [given: FOUNDING.md decision 5]
- may-merge-deploys: yes [given: FOUNDING.md decision 5, "merging deploys automatically"]
- require-ci: yes [default]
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
- Other checks: `node --test .github/scripts/auto-approve.test.cjs`; `bash scripts/engineering/check-actions-pinned.sh`; `bash scripts/engineering/check-apple-project.sh` [inferred: workflows]
- Merge method: merge commits (`gh pr merge <n> --merge --match-head-commit <sha>`) [given: FOUNDING.md defaults]
- Approvals: main needs one approval; the auto-approve workflow gives it through kylejs-bot for pushes from Kyle's account, once Kyle sets kylejs-bot up (FOUNDING.md setup checklist); until then no pull request of Kyle's or the loop's can be approved or merged, and the loop raises a decision for it (docs/approvals.md, Requirements) [given: docs/approvals.md]
- Reverts when main breaks: no, ask [given]
- Worktrees: beside the main checkout, prefix `loop-`; branch `loop/<goal>/pillar-<n>` [default; Orca guide for the branch's ending]
- PR media: `loop-media` branch, fixture mail only [given]
- CI: required checks test-scripts, test-service, test-ios, build-image, actions-pinned, apple-project, loop-review. `publish-image` runs cancelled after quick merges are expected, not a red main [given]
- Ask first: adding a dependency beyond the approved list (GRDB, GoogleSignIn-iOS, Bugger 2.0.0, XcodeGen, modernc.org/sqlite); changing OAuth scopes; changing the egress list beyond Google, APNs and orca-api.fly.dev; any change to the deploy workflow or sandbox config; anything in the homelab repo [given: FOUNDING.md decision 5; answered]
- Never: write `.github/workflows`; sign in to a real account; touch the NAS; put real mail, tokens or addresses in the repo, PRs or media [given]

## Tracker

- Tool: Orca, guide `trackers/orca.md` [given: FOUNDING.md decision 2]
- Labels: goal, needs-human, loop-read, follow-up, main-fix, loop-owned, blocked, size:small, size:large. Intake looks up their IDs with `list_labels` and writes them into the run's GOAL.md; they are not kept in this public file [inferred: list_labels]
- Who decides: Kyle. Intake looks up his Orca user ID with `list_workspace_members` and writes it into the run's GOAL.md [default]
- Assign tasks to: nobody; the loop writes as Kyle, so use the `loop-owned` label [given: FOUNDING.md decision 2]
- Statuses, loop state, comments, decisions: as the Orca guide says (description log and last-line loop-state) [default]
- Status command: Orca `list_tasks` with the project ID, limit 100; `harness/loop-status.sh` [default]

## Models

- Fast tier: sonnet [default]
- Strong tier, and every review: opus [default]

## Limits

- Parallel tasks: 3; failures per task: 3; full reviews per task: 3; turns: 200 [given: FOUNDING.md defaults]

## Reaching the human

- A Claude app push: one per round that raises decisions, one when the run stops [answered 2026-12-11]
