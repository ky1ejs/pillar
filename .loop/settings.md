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

## Repo

- Repo: ky1ejs/pillar, public [inferred: git]
- Agent guidance: AGENTS.md at the repo root, written by the first task [given: FOUNDING.md defaults]
- Build and test, service: `nix shell nixpkgs#go -c scripts/test-service` (go build, go vet, go test -race) [given: FOUNDING.md; answered: Go through nix shell]
- Build and test, app: `scripts/test-ios` (xcodegen, then xcodebuild test) [given: FOUNDING.md]
- Other checks: `node --test .github/scripts/auto-approve.test.cjs`; `bash scripts/engineering/check-actions-pinned.sh`; `bash scripts/engineering/check-apple-project.sh` [inferred: workflows]
- Merge method: merge commits (`gh pr merge <n> --merge --match-head-commit <sha>`) [given: FOUNDING.md defaults]
- Approvals: main needs one approval; the auto-approve workflow gives it through kylejs-bot for pushes from Kyle's account [given: docs/approvals.md]
- Reverts when main breaks: no, ask [given]
- Worktrees: beside the main checkout, prefix `loop-`; branch `loop/<goal>/pillar-<n>` [default; Orca guide for the branch's ending]
- PR media: `loop-media` branch, fixture mail only [given]
- CI: required checks test-scripts, test-service, test-ios, build-image, actions-pinned, apple-project, loop-review. `publish-image` runs cancelled after quick merges are expected, not a red main [given]
- Ask first: adding a dependency beyond the approved list (GRDB, GoogleSignIn-iOS, Bugger 2.0.0, XcodeGen, modernc.org/sqlite); changing OAuth scopes; changing the egress list beyond Google, APNs and orca-api.fly.dev; any change to the deploy workflow or sandbox config; anything in the homelab repo [given: FOUNDING.md decision 5; answered]
- Never: write `.github/workflows`; sign in to a real account; touch the NAS; put real mail, tokens or addresses in the repo, PRs or media [given]

## Tracker

- Tool: Orca, guide `trackers/orca.md` [given: FOUNDING.md decision 2]
- Labels: goal cmxjjrieo0007r4gt4bk36owu; needs-human cmxjjrioz0009r4gti8da0jox; loop-read cmxjjrixc000br4gtu924x76x; follow-up cmxjjrjcg000dr4gtsp9zjnlz; main-fix cmxjjrjlo000fr4gt1wh8jslz; loop-owned cmxjjrjt6000hr4gt1qwuhdj2; blocked cmxjjrk2z000jr4gtcvhamp4t; size:small cmxjjrkbr000lr4gt3j74oey8; size:large cmxjjrkin000nr4gtlva1m18w [inferred: list_labels]
- Who decides: Kyle, Orca user cmmh64smt0000ogi7ufj8za48 [default]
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
