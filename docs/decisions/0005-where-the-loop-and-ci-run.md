# 0005. The loop runs on the owner's Mac; CI runs on GitHub's hosted runners

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 3; Orca decision PILLAR-2

**Context.** The agent loop needs a machine to run on, and the repo needs CI for Go and for iOS.

**Choice.** The loop runs in a Remote Control session on the owner's Mac, with write access to this repo (granted 2026-12-11). CI runs on GitHub-hosted runners, the iOS jobs on the macOS runner. The Mac's own self-hosted runners stay off this repo.

**Reason.** Standard GitHub-hosted runners are free in public repos. A self-hosted runner on a public repo can run code from anyone's pull request.

**Reopen if.** GitHub starts charging for these runners, or a job needs hardware the hosted runners lack.
