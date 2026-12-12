# 0005. The loop runs on the owner's Mac; CI runs on GitHub's hosted runners

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 3; Orca decision PILLAR-2

**Context.** The agent loop needs a machine to run on, and the repo needs CI for Go and for iOS.

**Choice.** The loop runs in a Remote Control session on the owner's Mac Studio. CI runs on GitHub's own runners, with the iOS build and tests on GitHub's macOS runner. The Mac's own CI runners stay off this repo.

**Write access.** Everything in this paragraph is from Orca decision PILLAR-2. On 2026-12-11 GitHub refused the loop's push of a `loop-media` branch with a 403. The Mac's guidance gives this owner's repos a read-only token unless the repo is picked for the write token. The owner then said "push access to pillar fixed" in the loop's session, and the loop recorded those words as the answer to PILLAR-2. The loop then checked that its push of `loop-media` succeeded.

**Reason.** The owner: "We can have CI for this project for free via GitHub infra I believe if it's public." FOUNDING.md, decision 3: GitHub's billing page, read on 11 December, says standard GitHub-hosted runners are free in public repos, and a self-hosted runner on a public repo can run code from anyone's pull request.

**Reopen if.** (proposed) GitHub starts charging for these runners, or a job needs hardware the hosted runners lack.
