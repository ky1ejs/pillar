# 0051. CI's `test-ios` job keeps a build cache for each runner

- **Date:** 2026-12-19
- **Source:** Kyle, PILLAR-D41 option A, 2026-12-19 22:33 UTC, answering the workflow decision of goal PILLAR-119: yes to an edit of the `test-ios` job in `.github/workflows/ci.yml` only, to give each runner its own build cache. Task PILLAR-120.
- **Changes:** decision 0048's key, which is also the key 0049 kept. The rest of 0048 and 0049 holds, and both stay as written.

**Context.** The first Pillar run on the Mac Studio (PR 98, run 50544490094, job 155959540150) logged 2,100 `Stale file` warnings, all under `/Users/runner/work/pillar/pillar/ios/build/DerivedData/`. The Studio works in `/Users/admin/actions-runner/_work/pillar/pillar`, GitHub's `xcode-27` runner in `/Users/runner/work/pillar/pillar`. 0048's key was the same on both, so the Studio restored a DerivedData that a job on GitHub's runner saved, whose build database lists files under the other root.

**Choice.** This record is Kyle's yes, quoted above, to this change to the `test-ios` job in `ci.yml`, despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers nothing else in that file and no other workflow.

- **Key:** the restore step's key and restore key gain `-studio` after the OS when `needs.runner.outputs.studio` is `true`: `test-ios-macOS-studio-xcode-<hash of .xcode-version>-<hash of ios/Package.resolved and ios/project.yml>`. On GitHub's runner the expression gives the key of 0048 exactly, so the caches main saved there still hit.
- **Restore key:** the Studio's is `test-ios-macOS-studio-xcode-<hash>-`. It is not a prefix of GitHub's keys, nor theirs of it, so neither runner restores the other's.
- **Save:** the save step uses the restore step's primary key, so it saves under the runner's own key with no further change.
- **Runner:** told apart by `needs.runner.outputs.studio`, so the Studio's label stays written only in `mac-runner.yml` (0050).
- **Forks:** a fork's pull request goes to GitHub's runner (0050), which computes the key without `-studio`. It reads only its own and the base's caches, as before, and can't restore the Studio's.

**Reason.** A build database that lists another root's files costs a warning each and gives Xcode nothing to reuse, so a shared key made a cache from the other runner worse than none. A key per runner keeps both caches useful. They add up to about 2 GB (0048: 0.9 to 1.1 GB each), well under the repo's 10 GB.

**Alternative.**

- Building in a fixed path on both runners: the Studio's workspace root is its runner's, and changing it means changing the Studio's image, which is homelab's.
- Dropping the cache on the Studio: loses the 53 s build for testing the cache gives.

**Reopen if.** (proposed) A runner's cache entries crowd other caches out of the 10 GB, or a third runner is added.
