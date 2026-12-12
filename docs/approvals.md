# Approvals

`main` needs one approving review, given after the pull request's most recent push by someone other than the person who pushed it. Kyle chose this so that an outside contributor's pull request never merges without his review (FOUNDING.md, follow-up D).

`.github/workflows/auto-approve.yml` approves a pull request into `main` when a repository admin opened it from a branch of this repository, and admins made every push to that branch since it was created, the creating push included. The repository's activity log shows who pushed. An admin who pushes commits vouches for them, whoever wrote them. Kyle's own pull requests and the agent loop's, which push from his account, are approved this way. A push by anyone else, or a pull request from a fork, needs an admin's review, and so does a branch older than the log reaches.

The approval comes from the kylejs-bot GitHub App. The workflow and its script are copied from ky1ejs/Bugger, which documents the same setup in its `RELEASING.md`.

## How it stays safe

- The workflow runs on `pull_request_target`, so GitHub runs `main`'s copy of it, never a pull request's. It checks out only `main`, so it runs `main`'s copy of the script too.
- The app's ID and private key are the `KYLEJS_BOT_APP_ID` and `KYLEJS_BOT_APP_PRIVATE_KEY` secrets of the `kylejs-bot` environment, which only `main` can use. So no workflow on another branch can mint the app's token and approve its own pull request.
- Each run asks for a token for this repository alone, with write access to pull requests only. The job's own token does the reads.
- Without the secrets, nothing is approved, and the Auto-approve job fails with an error naming the missing ones.

The key is shared by every repository kylejs-bot is installed on. Anyone who reads it could approve pull requests and push to any branch a ruleset doesn't protect, in all of them, so treat it like the password of a collaborator with write access. Keep it only in environments limited to `main`. If it leaks, delete it in the app's settings and set a new one everywhere.

A leaked key could also approve a fork's pull request and try to merge it, because the fork's owner made that pull request's pushes. In Pillar a merge to `main` deploys to the NAS (FOUNDING.md, follow-up B), so the ruleset's required checks must stop that merge. kstack's `loop-review` check does: it passes only on a cold review that clears the pull request, a fork's pull request gets a read-only token that can't set it, and kylejs-bot has no access to commit statuses. So install kylejs-bot here only once `main` requires `loop-review`. To take a contribution from a fork, push the commits you vouch for to a branch of this repository and open a new pull request from it.

Bugger also requires a tag ruleset before it installs kylejs-bot, because Swift Package Manager reads its tags as releases. Pillar deploys only images that `main`'s workflow built, not tags, so it doesn't need one.

## When it doesn't approve

Kyle is this repository's only admin, and GitHub doesn't let an author approve their own pull request. So when the workflow declines one of his or the loop's pull requests, nobody else can approve it. The job's log says why:

- **"The activity log doesn't show every push":** GitHub can take more than a few seconds to log a push. Re-run the Auto-approve job from the pull request's checks, or edit the pull request's description. Either runs `main`'s copy again.
- **Someone else pushed, or the branch is older than the log reaches:** push the commits you vouch for to a new branch from your account, and open a new pull request from it.
- **"Couldn't check this PR":** a read failed. Re-run the job.
- **"This job can't see KYLEJS_BOT_APP_ID" (or the private key):** the secret isn't in the `kylejs-bot` environment, or has another name. If the environment itself was deleted, this workflow recreated it with no branch limit, so check that first: `gh api repos/ky1ejs/pillar/environments/kylejs-bot/deployment-branch-policies --jq '.branch_policies[].name'` should print `main` alone. If it prints anything else or fails, limit the environment to `main` before adding a secret. `gh secret list --repo ky1ejs/pillar --env kylejs-bot` lists what the environment holds. Set the app ID with `gh secret set KYLEJS_BOT_APP_ID --repo ky1ejs/pillar --env kylejs-bot --body <app ID>`, and the key from its file with `gh secret set KYLEJS_BOT_APP_PRIVATE_KEY --repo ky1ejs/pillar --env kylejs-bot < <path to the .pem>`, because a key pasted at the prompt may keep only its first line. Then re-run the job.

## Requirements

- kylejs-bot is installed on this repository, with read and write access to contents and pull requests and no access to workflows. Its approval counts toward the required review only with write access to contents.
- The `kylejs-bot` environment exists, is limited to the `main` branch, and holds the two secrets. Create and limit it before adding the secrets: GitHub creates a missing environment, with no branch limit, the first time a workflow names it.
- An Actions event policy allows `pull_request_target` for `.github/workflows/auto-approve.yml`. Since 2 December 2026, GitHub blocks that trigger in public repositories unless such a policy allows it. Add it under the repository's Settings, Actions, Policies, and use workflow file targeting so that it allows this workflow alone.
- The `main` ruleset requires a pull request with one approval, approval of the most recent reviewable push, resolved conversations and the required checks, `loop-review` among them, with no bypass.
- Default workflow permissions are read-only, and every workflow that runs a pull request's code asks for no write access, except `loop-review.yml`, which needs `statuses: write` to set the `loop-review` status. A fork's pull request still gets a read-only token there. A branch of this repository could change its copy to post a passing status, but pushing a workflow change needs access to workflows. Only Kyle's account has it: the loop, which pushes as Kyle, is blocked from editing workflows, and kylejs-bot has no access to workflows. Never give kylejs-bot that access.
- "Allow GitHub Actions to create and approve pull requests" is off. With it on, any workflow could approve a pull request with GitHub Actions' own token.
