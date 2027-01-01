# Approvals

`main` needs one approving review, given after the pull request's most recent push by someone other than the person who pushed it, and a passing `review-gate` status. Kyle chose the approval so that an outside contributor's pull request never merges without his review (FOUNDING.md, follow-up D). The review gate is kstack's, from the engineering rules' `github.md` ("Approvals: the review gate and the approver app"). Decision 0028 records why it replaced the `loop-review` check and the Auto-approve workflow.

## What the gate passes

The gate judges every PR bound for `main`: one that targets it, and one in a GitHub stack whose base is `main`, which GitHub holds to `main`'s rules whatever branch it targets (decision 0189).

`.github/workflows/review-gate.yml` sets the `review-gate` commit status on a pull request's latest commit. Its logic is `.github/scripts/review-gate.cjs`, tested by `review-gate.test.cjs` beside it. The status is success in three cases:

- **Admins made every push.** A repository admin opened the pull request from a branch of this repository, and admins made every push to that branch since it was created, the creating push included. The repository's activity log shows who pushed. An admin who pushes commits vouches for them, whoever wrote them.
- **An admin approved the latest commit.** This is how anyone else's pull request, a fork's included, gets through: Kyle reviews it, and his approval is also the one approval the ruleset needs.
- **Dependabot's minor and patch updates.** Dependabot opened the pull request and made every push, no dependency in it is a major, its branch isn't a `dependabot/github_actions/…` one, and it changes nothing under `.github/`. Majors, GitHub Actions updates and updates with no update type wait for Kyle.

Otherwise the status is pending. An admin's request for changes holds a pull request in every case, and a new push sets the status back to pending until the gate runs again.

In the first and third cases nobody has approved, so the kylejs-bot GitHub App approves the pull request. For a Dependabot update it also sets the pull request to auto-merge with a merge commit, or merges it straight away when its checks have already passed.

## What the gate can't tell apart

The gate reads who pushed, and nothing else. An agent that pushes with Kyle's token is Kyle to GitHub, so its pull requests pass as admin pushes and kylejs-bot approves them, exactly like a pull request Kyle wrote by hand. **The gate tells agents' pull requests apart from Kyle's own by nothing.** It doesn't check that anyone reviewed them.

For the agent loop's pull requests that check is the loop's own. Before the loop merges a pull request it runs its merge gate script (kstack's `agent-loop` plugin, `harness/merge-gate.sh`), which refuses the merge unless the latest cold review says "ok to merge" with no blocking findings and covers the pull request's current changes. The script reads the review itself; no commit status stands in for it. GitHub doesn't enforce this: it holds only for agents that run the loop's merge gate. An agent session outside the loop that pushes with Kyle's token gets the gate's pass and the app's approval, and can merge once CI is green.

## How it stays safe

- `pr-events.yml` runs on every pull request and review and does nothing. Its completion starts `review-gate.yml` through `workflow_run`, so GitHub runs `main`'s copy of the workflow and of the script, never a pull request's. No workflow here uses `pull_request_target`.
- The ruleset requires `review-gate` from the GitHub Actions app (integration 15368). A status of that name set with a personal token, or by any other app, doesn't count. A fork's own runs get a read-only token, so they can't set it either.
- The app's ID and private key are the `KYLEJS_BOT_APP_ID` and `KYLEJS_BOT_APP_PRIVATE_KEY` secrets of the `kylejs-bot` environment, which only `main` can use. So no workflow on another branch can mint the app's token and approve its own pull request.
- Each run asks for a token for this repository alone. It has write access to pull requests only, plus contents for a Dependabot update, since setting auto-merge needs it. The job's own token does the reads.
- Without the secrets, the status is still set and nothing is approved.

The key is shared by every repository kylejs-bot is installed on. Anyone who reads it could approve pull requests and push to any branch a ruleset doesn't protect, in all of them, so treat it like the password of a collaborator with write access. Keep it only in environments limited to `main`. If it leaks, delete it in the app's settings and set a new one everywhere.

A leaked key could approve a fork's pull request, because the fork's owner made that pull request's pushes. In Pillar a merge to `main` deploys to the NAS (FOUNDING.md, follow-up B), so something else must stop that merge. The gate does: a fork's pull request stays pending until an admin approves it, and kylejs-bot has no access to commit statuses or workflows, so its key can neither set `review-gate` nor change the workflow that does.

Bugger also requires a tag ruleset before it installs kylejs-bot, because Swift Package Manager reads its tags as releases. Pillar deploys only images that `main`'s workflow built, not tags, so it doesn't need one for the app. The engineering rules ask for one on every repo all the same; Pillar doesn't have it yet.

## When it doesn't pass

The status's description on the pull request says why, and the Review gate run it links to has the log.

- **"Waiting for an admin to approve" on Kyle's or the loop's own pull request:** Kyle is this repository's only admin, and GitHub doesn't let an author approve their own pull request. The usual cause is that GitHub took more than a few seconds to log a push. Re-run the Review gate run, or edit the pull request's description, which starts a new one. If someone else pushed, or the branch is older than the log reaches, push the commits you vouch for to a new branch from your account and open a new pull request from it.
- **"Couldn't check this PR":** a read failed. Re-run the Review gate run.
- **No `review-gate` status at all:** no PR events run has finished for this commit since the gate reached `main`. Push, or edit the pull request's description. A pull request that deletes or breaks `pr-events.yml` never gets a status and can't merge.
- **To hold back one Dependabot update:** request changes on it. Turning auto-merge off isn't enough: the next run turns it back on.

## Requirements

- kylejs-bot is installed on this repository, with read and write access to contents and pull requests and nothing else. Its approval counts toward the required review only with write access to contents. Never give it access to commit statuses or workflows.
- The `kylejs-bot` environment exists, is limited to the `main` branch, and holds the two secrets. Create and limit an environment before adding secrets: GitHub creates a missing environment, with no branch limit, the first time a workflow names it.
- The `main` ruleset requires a pull request with one approval, approval of the most recent push, dismissal of earlier approvals on a push, resolved conversations, the CI checks (`test-scripts`, `test-service`, `test-ios`, `build-image`, `actions-pinned`, `apple-project`) and `review-gate` from the GitHub Actions app. Each of those CI checks is a job in `ci.yml`, which also ends with `ci-complete`, one status that waits for every job there and fails when any failed or was skipped because another failed (decision 0172). It isn't required yet: once it has passed on main, Kyle changes the ruleset to require `ci-complete` and `review-gate` in place of the seven. It should also require `git-lfs` (decision 0037); it doesn't yet, so `test-scripts` still runs the LFS check too. It doesn't require branches to be up to date: with approval after the last push required, every update from `main` would need a new approval.
- Only admins can push to this repository. The gate trusts admins' pushes, and a workflow on any branch someone can push to could ask for `statuses: write` and set the gate's status from GitHub Actions.
- Default workflow permissions are read-only, and every workflow sets top-level `permissions:`. Only `review-gate.yml`'s `gate` job asks for `statuses: write`, and it runs `main`'s code.
- "Allow GitHub Actions to create and approve pull requests" is off. With it on, any workflow could approve a pull request with GitHub Actions' own token.
- No Actions event policy allows `pull_request_target`. The Auto-approve workflow needed one; nothing does now.
