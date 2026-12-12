# 0018. Main needs one approval; a GitHub App approves admins' pull requests

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, follow-up D; docs/approvals.md; Orca decision PILLAR-23

**Context.** kstack's ruleset template requires no approval. The owner is the only admin and can't approve their own pull requests, and the loop pushes from the owner's account.

**Choice.** Main's ruleset requires one approval of the latest push. The Auto-approve workflow, copied from Bugger, approves a pull request through a GitHub App when admins made every push to its branch. The app's secrets sit in an environment only main can use. The app was installed once main required the `loop-review` check, and its setup was finished on 2026-12-11.

**Reason.** The owner: "I prefer to require one so that if people start contributing, they do not automatically get approval." The `loop-review` check stops a leaked app key from merging a fork's pull request, which matters because a merge deploys.

**Reopen if.** The repo gets a second admin, the app's key leaks, or `loop-review` stops being required.
