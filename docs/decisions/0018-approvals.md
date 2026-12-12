# 0018. Main needs one approval; a GitHub App approves admins' pull requests

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, follow-up D and "Setup checklist"; docs/approvals.md; Orca decision PILLAR-23

**Context.** kstack's ruleset template requires no approval. The owner is the only admin and can't approve their own pull requests, and the loop pushes from the owner's account.

**Choice.** Main's ruleset requires one approval. The Auto-approve workflow, copied from Bugger, approves a pull request through the kylejs-bot GitHub App when admins made every push to its branch. The app's secrets sit in a `kylejs-bot` environment that only main can use. The app is installed only once main requires kstack's `loop-review` check.

**State of the setup.** On 2026-12-11 the owner said "PRs are being approved now" in the loop's session, and the loop recorded those words as the answer to Orca decision PILLAR-23. PILLAR-23's log says the loop then saw kylejs-bot's approvals on PRs 3, 4 and 5, which those PRs' reviews on GitHub show. Its log line of 2026-12-11 22:35 says: "The loop could not check the environment's branch limit, the Actions policy or the default workflow permissions; its token can't read them." That no longer holds for the branch limit. On 2026-12-12, `gh api repos/ky1ejs/pillar/environments/kylejs-bot/deployment-branch-policies` returned one policy, `{"name":"main","type":"branch"}`, and `gh api repos/ky1ejs/pillar/environments/kylejs-bot` returned `can_admins_bypass: true`. Whether that bypass lets an admin's run on another branch use the environment wasn't checked. The Actions policy and the default workflow permissions are still unchecked. `FOUNDING.md`'s checklist item for setting up kylejs-bot is still unticked.

**Reason.** The owner: "I prefer to require one so that if people start contributing, they do not automatically get approval." The `loop-review` check is what stops a leaked key from merging a fork's pull request, and a merge deploys (follow-up D).

**Reopen if.** (proposed) The repo gets a second admin, the app's key leaks, or `loop-review` stops being required.
