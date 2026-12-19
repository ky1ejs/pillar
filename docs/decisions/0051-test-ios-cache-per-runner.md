# 0051. CI's `test-ios` job keeps a build cache for each runner

- **Date:** 2026-12-19
- **Source:** Kyle, Orca decision PILLAR-D41, option A, "yes: the `test-ios` job in `ci.yml`, for this goal", answered 2026-12-19 22:33 UTC with no note. The question was "May the loop edit the `test-ios` job in `.github/workflows/ci.yml` for goal PILLAR-119 (Mac Studio CI), with each change named in a decision record?". Task PILLAR-120.
- **Changes:** decision 0048's key, which is also the key 0049 kept. The rest of 0048 and 0049 holds, and both stay as written.

**Context.** The first Pillar run on the Mac Studio (PR 98, run 50544490094, job 155959540150, runner `mac-studio-2-20261219165455`, working directory `/Users/admin/actions-runner/_work/pillar/pillar`) restored `test-ios-macOS-xcode-3bc8c373…-72560fbd…` and logged 2,100 `Stale file` warnings, all under `/Users/runner/work/pillar/pillar/ios/build/DerivedData/`. That cache was saved by main's push run 49332226820, job 151804250807, on GitHub's `xcode-27-arm64` runner, working directory `/Users/runner/work/pillar/pillar` (`Cache saved with key: test-ios-macOS-xcode-3bc8c373…-72560fbd…` at 2026-12-14T16:34:07Z). 0048's key was the same on both runners, so the Studio restored a DerivedData whose build database lists files under the other root.

**Choice.** This record carries Kyle's yes, quoted on the Source line, to this change to the `test-ios` job in `ci.yml`, despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers nothing else in that file and no other workflow.

- **Key:** the restore step's key and restore key gain `-studio` after the OS when `needs.runner.outputs.studio` is `true`: `test-ios-macOS-studio-xcode-<hash of .xcode-version>-<hash of ios/Package.resolved and ios/project.yml>`. On GitHub's runner the expression gives the key of 0048 exactly, so the caches main saved there still hit.
- **Restore key:** the Studio's is `test-ios-macOS-studio-xcode-<hash>-`. It is not a prefix of GitHub's keys, nor theirs of it, so neither runner restores the other's.
- **Save:** the save step uses the restore step's primary key, so it saves under the runner's own key with no further change.
- **Runner:** told apart by `needs.runner.outputs.studio`, so the Studio's label stays written only in `mac-runner.yml` (0050).
- **Forks:** a fork's pull request runs on GitHub's runner (0050) and computes the key without `-studio`. It could restore main's Studio cache only by editing the key in its own `ci.yml`, which exposes nothing beyond this public repo's build output. It can never save a cache that main or another pull request reads.

**Reason.** A build database that lists another root's files costs a warning each and gives Xcode nothing to reuse, so a shared key made a cache from the other runner worse than none. A key per runner keeps both caches useful. They add up to about 2 GB (0048: 0.9 to 1.1 GB each), well under the repo's 10 GB.

**Alternative.**

- Building in a fixed path on both runners: the Studio's workspace root is its runner's, and changing it means changing the Studio's image, which is homelab's.
- Dropping the cache on the Studio: loses what a Studio cache saves. A Studio build with no cache took 62 s to build for testing (PR 100's first run, job 155978273015); the run that restores the Studio cache is on PR 100's CI run of its next head.

**Reopen if.** (proposed) A runner's cache entries crowd other caches out of the 10 GB, or a third runner is added.
