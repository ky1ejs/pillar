# 0042. A script `ci-changed` doesn't name selects every target

- **Date:** 2026-12-14
- **Source:** PILLAR-86, from PILLAR-78's rebase report; supersedes decision 0038's rule that an unmatched path selects none, for `scripts/`

**Context.** Decision 0038 says a path no pattern matches selects no target. `scripts/check-ios-launch` was added to main while that change waited to merge; `scripts/test-ios` runs it, but the mapping didn't name it, so a pull request that changed only that script skipped `test-ios`. Each new script a target's tests run would repeat the gap.

**Choice.** In `targets_for`, a file under `scripts/` that no pattern names selects every target. The mapping names a script only when it is known to belong to one target (`scripts/test-service`, `scripts/build`, `scripts/test-ios`, `scripts/check-ios-launch`, `scripts/generate-ios-project`), to both (`scripts/generate-api`, `scripts/ci-changed`) or to none (the scripts only `scripts/test-scripts` exercises, `scripts/testflight`, the three checks in `scripts/engineering/`, and `Gemfile` with its lock, which only fastlane reads). Every other path that matches no pattern, such as docs, still selects none. Everything else in 0038 stands.

**Reason.** The mapping can't know a new script's job, and a missed target costs an untested merge while a spare one costs a slower run. Failing open for scripts follows 0038's own rule that a change it can't work out selects everything.

**Alternative.** Keep "unmatched selects none" and rely on whoever adds a script to map it. That is the rule that let `scripts/check-ios-launch` through.

**Reopen if.** Scripts change so often that every new one running both targets costs more than the gaps it closes.
