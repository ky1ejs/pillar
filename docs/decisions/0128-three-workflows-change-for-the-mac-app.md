# 0128. Three workflows change for the Mac app: `ci.yml`, `testflight.yml` and `engineering-checks.yml`

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D112, option A, "Yes, these changes", on 2026-12-27; he wrote no words of his own. The question he answered was "May the loop make these changes to three workflows for the Mac app: `ci.yml`, `testflight.yml` and `engineering-checks.yml`?" This is the record `AGENTS.md` asks for ("a decision record that names the workflow and the change"); [0092](0092-one-diff-check-picks-jobs-and-labels.md) is the model. Builds on 0092 and 0038.

Kyle's yes covers these changes and no others; a change outside the list is asked again. Each is made only once this record is on main. The gate workflows `review-gate.yml` and `pr-events.yml` are never edited, and `pr-labels.yml`, `mac-runner.yml`, `image.yml` and `scripts.yml` are not touched.

**`.github/workflows/ci.yml`** (PILLAR-270)

- The `changes` job gains a `mac` output, with `mac` added to its loop and its fallback list. `scripts/ci-changed` gains the `mac` target and label: `ios/PillarMac/**` selects `mac`; the shared package `ios/Modules/**` and `ios/project.yml` select `ios` and `mac`; `ios/Pillar/**` selects `ios` only.
- A new job `test-mac`: the same `needs`, `if`, runner choice, Xcode selection and build cache steps as `test-ios`, with its own cache key, running `scripts/test-mac` (the module tests on the Mac with no simulator, the Mac app's tests, and a launch of its Release build).
- The `dead-code-ios` job also runs when `mac` is selected, and scans both apps in one pass, since shared modules can only be judged with both in view. Its name stays.
- `test-ios` keeps its name and stays a required check. It stops running the module tests once `test-mac` does.

**`.github/workflows/testflight.yml`** (PILLAR-284, only because Mac builds ship through TestFlight, 0127)

- A second job `upload-mac`, with the triggers, runner, `testflight` environment, secrets and concurrency rule of `upload`, running `scripts/testflight config` and `scripts/testflight upload mac`. It runs only while a new repository variable `TESTFLIGHT_MAC_READY` is `true`, so main stays green until Kyle's signing setup is done.

**`.github/workflows/engineering-checks.yml`** (PILLAR-285)

- A new job `swift-modules` running `bash scripts/engineering/check-swift-modules.sh`, the `engineering` plugin's check that no feature module imports another and no shipping module imports a test helper (0126).

**Kyle's, not the loop's.** Adding `test-mac` to main's required checks once it has run green (a skipped job passes a required check, so it is safe to require), and setting `TESTFLIGHT_MAC_READY`. Whether the token may push workflow files can't be read ahead; the first push tells. Open pull request 188 rewrites parts of `ci.yml`: the loop rebases over it, or waits if Kyle says so.

**`.loop/settings.md`.** Its line "Never: write `.github/workflows`" is changed by PILLAR-262 to match `AGENTS.md`: workflows need Kyle's recorded yes, and only the gate workflows are never edited. PILLAR-D108, point 8, approved that change.

**Reason (the draft's, accepted by choosing it).** Each change is the smallest that gives the Mac app the tests, dead code check and target selection the iPhone app already has, and none touches a gate workflow or adds a secret; `upload-mac` reads the ones `upload` already reads, from the same main-only environment. Without the `ci.yml` changes the Mac app would have no CI job and would depart from two required rules.

**Reopen if.** A workflow change not listed here is needed, such as a Mac job in a workflow other than these three: it is asked again.
