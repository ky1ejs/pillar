# 0005. The loop runs on the owner's Mac; CI runs on GitHub's hosted runners

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 3; Orca decision PILLAR-2

**Context.** The agent loop needs a machine to run on, and the repo needs CI for Go and for iOS.

**Choice.** The loop runs in a Remote Control session on the owner's Mac Studio. CI runs on GitHub's own runners, with the iOS build and tests on GitHub's macOS runner. The Mac's own CI runners stay off this repo.

**Write access.** The Mac's sessions had read-only access at first. On 2026-12-11 the owner answered the Orca decision "push access to pillar fixed", and the loop's push of the `loop-media` branch succeeded the same day.

**Reason.** The owner: "We can have CI for this project for free via GitHub infra I believe if it's public." GitHub's billing page says standard GitHub-hosted runners are free in public repos. A self-hosted runner on a public repo can run code from anyone's pull request.

**Reopen if.** (proposed) GitHub starts charging for these runners, or a job needs hardware the hosted runners lack.
