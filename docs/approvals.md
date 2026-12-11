# Approvals

`main` needs one approving review, given after the pull request's most recent push by someone other than the person who pushed it. Kyle chose this so that an outside contributor's pull request never merges without his review (FOUNDING.md, follow-up D).

`.github/workflows/auto-approve.yml` approves a pull request into `main` when a repository admin opened it from a branch of this repository, and admins made every push to that branch since it was created, the creating push included. The repository's activity log shows who pushed. An admin who pushes commits vouches for them, whoever wrote them. Kyle's own pull requests and the agent loop's, which push from his account, are approved this way. A push by anyone else, or a pull request from a fork, needs an admin's review, and so does a branch older than the log reaches.

The approval comes from the kylejs-bot GitHub App. The workflow and its script are copied from ky1ejs/Bugger, which documents the same setup in its `RELEASING.md`.

## How it stays safe

- The workflow runs on `pull_request_target`, so GitHub runs `main`'s copy of it, never a pull request's. It checks out only `main`, so it runs `main`'s copy of the script too.
- The app's ID and private key are the `KYLEJS_BOT_APP_ID` and `KYLEJS_BOT_APP_PRIVATE_KEY` secrets of the `kylejs-bot` environment, which only `main` can use. So no workflow on another branch can mint the app's token and approve its own pull request.
- Each run asks for a token for this repository alone, with write access to pull requests only. The job's own token does the reads.
- Without the secrets, nothing is approved.

The key is shared by every repository kylejs-bot is installed on. Anyone who reads it could approve pull requests and push to any branch a ruleset doesn't protect, in all of them, so treat it like the password of a collaborator with write access. Keep it only in environments limited to `main`. If it leaks, delete it in the app's settings and set a new one everywhere.

## Requirements

- kylejs-bot is installed on this repository, with read and write access to contents and pull requests and no access to workflows. Its approval counts toward the required review only with write access to contents.
- The `kylejs-bot` environment exists, is limited to the `main` branch, and holds the two secrets. Create and limit it before adding the secrets: GitHub creates a missing environment, with no branch limit, the first time a workflow names it.
- An Actions policy allows `pull_request_target` for `.github/workflows/auto-approve.yml`. GitHub blocks that trigger on public repositories by default.
- The `main` ruleset requires a pull request with one approval, approval of the most recent reviewable push, resolved conversations and the required checks, with no bypass.
- Default workflow permissions are read-only, and every workflow that runs a pull request's code asks for no write access.
- "Allow GitHub Actions to create and approve pull requests" is off. With it on, any workflow could approve a pull request with GitHub Actions' own token.
