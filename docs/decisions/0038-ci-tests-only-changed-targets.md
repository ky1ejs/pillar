# 0038. CI tests only the targets a change touches; the API contract selects both

- **Date:** 2026-12-13
- **Source:** Kyle, in an agent session on 2026-12-13: "CI only tests the targets that diffed, with the contracts causing both server and client to be tested"; goal PILLAR-74, task PILLAR-78

**Context.** Every pull request ran the service's tests and the app's, whatever it changed. The app's run needs a macOS runner, so a docs or service change waited on it for nothing. The OpenAPI goal (PILLAR-74) adds a contract in `api/` that both sides generate code from, so a change there must test both.

**Choice.** `scripts/ci-changed BASE HEAD` prints the targets (`service`, `ios`) whose files differ between two commits. Its `targets_for` function holds the whole mapping: `api/`, the code generator, `scripts/ci-changed` itself, `ci.yml` and `.tool-versions` select both; `service/` and the service's scripts select the service; `ios/`, the app's scripts and `.xcode-version` select the app; anything else, such as docs, selects neither. CI's `test-service` and `test-ios` and `image.yml`'s pull-request `build-image` still start on every run and report under the same names, since they are required checks, and skip their expensive steps with a notice when their target isn't selected. On a pull request the change is the PR's base against the merge commit CI tests; on a push to main, the commit before the push against the pushed one. When the change can't be worked out (no base, a base the clone lacks, a force-push), every target is selected. `publish-image` and the gate and release workflows don't use it. Nor does `engineering-checks.yml`'s `apple-project`: it reads every workflow, any committed `.xcodeproj` and YAML outside `.github`, not only the app's files, and takes seconds on Linux, so it runs on every change rather than being gated on a target narrower than its inputs.

This is Kyle's yes to editing `ci.yml`, `engineering-checks.yml` and `image.yml`'s `build-image` for target selection (in the end `engineering-checks.yml` is left as it was), despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers nothing else in those files.

**Reason.** Tests that can't be affected by a change only cost time and runner minutes. Failing open means a change it can't work out costs a slower run, never an untested merge. A path missing from the mapping can still let a change merge untested, so the mapping lists shared inputs explicitly and a new one is added with the file that needs it. A diff in a script with git, rather than a paths filter or a third-party action, keeps the mapping testable on throwaway repos (`scripts/test-ci-changed`) and adds no dependency.

**Alternative.** `on.pull_request.paths` filters, which skip the whole workflow, so a required check never reports and blocks the merge. A third-party changed-files action, which is a new dependency with the job's token.

**Reopen if.** A change outside a target's paths breaks it and the mapping can't say so, or the targets' tests become fast enough that selecting them isn't worth the mapping.
