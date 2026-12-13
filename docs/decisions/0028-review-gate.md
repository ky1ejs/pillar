# 0028. The review gate replaces the `loop-review` check and the Auto-approve workflow

- **Date:** 2026-12-13
- **Source:** Kyle's request in an agent session on 2026-12-13; the engineering skill's `github.md`, "The default branch" and "Approvals: the review gate and the approver app"; docs/approvals.md
- **Supersedes:** [0018](0018-approvals.md)

**Context.** Under 0018, main required one approval and kstack's `loop-review` commit status, and the Auto-approve workflow gave the approval through kylejs-bot on `pull_request_target`. `loop-review.yml` set its status from the newest review carrying a `loop-review:` line. Any account with the owner's token could write that review, and the ruleset took the status from any source. Nothing started the review the status waited for, so a pull request the loop didn't open, a person's or Dependabot's, stayed blocked. GitHub has blocked `pull_request_target` on public repos since 2 December 2026, so Auto-approve also needed an Actions policy as an exception.

**Choice.** Main still requires one approval, given after the last push. kstack's review gate replaces both pieces: `review-gate.yml`, started by `pr-events.yml` through `workflow_run`, sets a `review-gate` status that the ruleset requires from the GitHub Actions app, and its `approve` job gives kylejs-bot's approval. `auto-approve.yml`, its script and test, and `loop-review.yml` are deleted. The gate passes when admins made every push to an admin's pull request, when an admin approved the latest commit, or for Dependabot's minor and patch updates outside GitHub Actions and `.github/`, which kylejs-bot also sets to auto-merge. The app keeps its `kylejs-bot` environment and the `KYLEJS_BOT_APP_ID` and `KYLEJS_BOT_APP_PRIVATE_KEY` secrets, where kstack's template names an `approver-app` environment and an `APPROVER_APP_CLIENT_ID` variable, so the owner changes no environment, secret or variable. The ruleset also stops requiring branches to be up to date and starts dismissing approvals on a push, as the template does.

**What it doesn't check.** An agent pushing with the owner's token passes the gate as an admin push; the gate tells it apart from the owner by nothing. The agent loop still refuses to merge its own pull requests without a current passing cold review, through its merge gate script (`harness/merge-gate.sh` in kstack's `agent-loop` plugin), which reads the review itself. GitHub no longer enforces that review.

**Changes to earlier defaults.** FOUNDING.md's proposed default that kylejs-bot doesn't approve Dependabot's pull requests (0021, "Proposed, not settled") no longer holds for minor and patch updates outside GitHub Actions. FOUNDING.md's follow-up D describes the setup 0018 recorded and is left as written.

**Reason.** Kyle's request: "the `loop-review` status was set from a comment any account with the owner's token could write and nothing started the review it waited for, so it blocked human and Dependabot PRs; the review gate passes on who opened and pushed, which GitHub records itself."

**Takes effect.** The workflows work once they are on main. The ruleset change, and removing the Actions policy for `pull_request_target`, are the owner's to make after that; the pull request that added this record lists them. Until the ruleset changes, main still requires `loop-review`.

**Reopen if.** (proposed) The repo gets a second admin or a collaborator who can push, the app's key leaks, `review-gate` stops being required from the GitHub Actions app, or agents get a GitHub identity of their own, after which the gate could tell their pushes from the owner's.
