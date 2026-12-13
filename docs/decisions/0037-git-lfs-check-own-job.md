# 0037. The Git LFS check runs as its own `git-lfs` job

- **Date:** 2026-12-13
- **Source:** Kyle's request on 2026-12-13 to make the LFS check its own check
- **Supersedes:** [0034](0034-git-lfs-for-large-binaries.md), where the check runs. What belongs in LFS and how the check decides are unchanged.

**Context.** Decision 0034 ran `scripts/engineering/check-lfs.sh` at the end of `scripts/test-scripts`, because agents don't edit workflows. A file that should have been in LFS then showed as a failed `test-scripts`, the same check that reports the review gate's, the TestFlight script's and the signing lanes' tests, so the status didn't say what was wrong. 0034 proposed moving the check to its own job in `engineering-checks.yml`.

**Choice.** The `Engineering checks` workflow has a `git-lfs` job that runs `bash scripts/engineering/check-lfs.sh`, beside `actions-pinned` and `apple-project`. Its checkout has no `lfs: true`, since the check reads blobs from the index. `scripts/test-scripts` still runs the check's own tests, `scripts/test-check-lfs`, with the other script tests. It also keeps running the check until the `main` ruleset requires `git-lfs`, because `test-scripts` is required and `git-lfs` isn't yet: taking the check out first would let a merge pass a red `git-lfs`. Once Kyle adds `git-lfs` to the ruleset, a follow-up takes the check out of `test-scripts`.

**Reason.** A separate status names the failure on the pull request, and the other repo checks already run this way. The check's tests stay in `test-scripts` because they test a script, like the rest of that job.

**Takes effect.** When this record merges. `git-lfs` joins the `main` ruleset's required checks only when Kyle adds it. Requiring it before this merges would hold every open pull request whose branch has no `git-lfs` job.

**Reopen if.** The repo checks move out of `engineering-checks.yml`, or the LFS check needs the LFS files themselves (proposed).
