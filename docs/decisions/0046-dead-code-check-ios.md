# 0046. The app is checked for dead code with Periphery, on a Release build's index store, in the `dead-code-ios` job

- **Date:** 2026-12-14
- **Source:** Kyle, in an agent session on 2026-12-13: "Dead code checking for all platforms/apps/services", and, on the app's check, "For periphery you can follow Cut's approach"; goal PILLAR-74 (its Constraints read the rule as approving Periphery), task PILLAR-80. Extends decision 0043, which added `scripts/dead-code`, the workflow and the service's check, and left the app to this task.

**Context.** Decision 0043 checks the service. Nothing checked the app's Swift. Cut, Kyle's other app, already runs Periphery in CI, and the `engineering` rules (`any-tech.md`, "Dead code"; `apple.md`) name Periphery for Swift and say to scan a Release build.

**Choice.** `scripts/dead-code ios` runs [Periphery](https://github.com/agoodkind/periphery) over the `Pillar` scheme's targets: the app, PillarStore and PillarSync. `scripts/dead-code` with no argument now checks the service and the app.

What is taken from Cut's approach:

- The tool and its pin: the `agoodkind/periphery` fork at `3.9.12-agoodkind.1`, the `macos-arm64` zip checked against its SHA-256, kept as a whole folder because the binary loads `libIndexStore.dylib` from beside it.
- The scan reads the index store of a clean Release build, with `--skip-build`, `--index-store-path` and `--strict`; Periphery never builds. Its own build is Debug, which compiles the `#if DEBUG` code (the fakes, the test hooks, `#Preview` helpers) whose users it can't all see. In Release that code isn't compiled, so it drops out of the scan.
- The config's shape (`ios/.periphery.yml`): the project, the scheme that ships, `skip_build`, `exclude_tests`, the `xcode` format, and `report_exclude` for generated code.
- What to do with a finding: delete it; wrap code only previews or Debug-only fakes use in `#if DEBUG`; use `// periphery:ignore` only where the code is used where Periphery can't see, with the reason.

Where this differs from Cut, and why:

- `retain_public` is not set. Cut is one app target, where the setting changes little. Here most of the logic is in two frameworks whose only importers are the app and each other, all in the scan, so a public declaration nothing uses is dead; retaining them would leave the frameworks' API unchecked. The `engineering` template says the same: the setting is for a framework that other code imports.
- A `periphery` on `PATH` that isn't the pinned release is not used with a warning; the script fetches the pinned one into `ios/build/tools/` instead, so a local run and CI always report the same code. On CI (`CI=true`), or with `PILLAR_FETCH_PERIPHERY=1`, it always fetches, as `scripts/generate-ios-project` does for XcodeGen. Nothing is installed outside the repo.
- The build is its own (`xcodebuild build`, Release, `generic/platform=iOS Simulator`, unsigned, `COMPILER_INDEX_STORE_ENABLE=YES`, packages from `ios/Package.resolved`) in `ios/build/DeadCode`, not one shared with the tests' job, so the job stands alone and the index store holds nothing but that build. The script removes the build and index folders first and keeps the package checkouts.

Code that only tests use counts as dead, since the test targets are neither built in Release nor scanned. This differs from the service, where `deadcode -test` makes the tests roots (decision 0043): tests can't be built in Release here, because they use the `#if DEBUG` fakes. Such code is deleted, moved into the tests, or, for a hook a test needs inside the app's code, wrapped in `#if DEBUG`.

CI: the job `dead-code-ios` in `.github/workflows/dead-code.yml`, on the `xcode-27` runner with Xcode selected from `.xcode-version`, as `test-ios`. It selects its target with `scripts/ci-changed` as the other jobs do (decision 0038) and skips with a notice when the app isn't selected. `scripts/dead-code` and the workflow now select both targets in the mapping; `ios/.periphery.yml` is under `ios/`. Kyle's rule and his approval of this job for the goal are his yes to editing that one workflow. The job is not a required check yet: the ruleset is Kyle's.

Tests: `scripts/test-dead-code` runs the app's check on stand-ins for `xcodebuild`, Periphery and `curl`: which Periphery it uses, what it passes to the build and the scan, that a finding exits 1 and is named, that Periphery's own failure or a failed build exits 2, and that a download with the wrong SHA-256 is refused. That Periphery finds an unused declaration in the real app is shown by a run with one added (exit 1, the declaration named), recorded in the pull request.

What it found on main when it was added, 19 findings, and what was done:

- Deleted: `Theme.tint`, `MainView.accessibilityIdentifier` (a second name for `InboxView.ID.list`), `Message.isUnread`, and from `MailStore` `saveBodyParts(_:messageID:)`, `bodyParts(messageID:)`, `thread(id:)` and `labels`. Only tests used the store's four; they now go through `apply(_:)` and `threadMessages(id:)`, with a reader of one message's body parts in the test targets.
- Moved into the tests: `Theme.colorSetNames`.
- Wrapped in `#if DEBUG`, being used only by Debug code or tests: `AppEnvironment`'s launch arguments (`fakeAuthArgument`, `fakeServiceArgument`, `fakeGmailArgument`, `keepStoreArgument`), `testHostVariable`, `isTestHost(_:)` and `value(of:in:)`; `AuthModel.hasScheduledRetry`; `SyncEngine.setObservers(callerWaiting:workerEnded:)`.
- Ignored with the reason beside each: `KeychainError.status` (read by the synthesised `==` and when the error is logged) and `PillarApp`'s `network` (held so the monitor keeps running).

**Reason.** As decision 0043: unused code costs every reader, and a check on each pull request catches it in the change that orphaned it. Periphery is the rules' tool for Swift and the one Cut already runs, so both repos read findings the same way. Reading a Release index store is what keeps the report free of false findings without a list of exclusions to maintain.

**Alternatives.** The original `peripheryapp/periphery`: archived (below). Periphery's own build (`periphery scan` with no index store): Debug, so every `#if DEBUG` helper is reported. Scanning the Debug index store `test-ios` already makes, with the tests as roots: no second build, but the fakes and preview helpers need retaining by hand, and the job would depend on another job's output. Xcode's and the compiler's own warnings: they see unused locals and private declarations, not unused internal or public ones.

**Pin and updates.** `agoodkind/periphery` `3.9.12-agoodkind.1`, released 2026-11-01, SHA-256 `5ac86b08e6535ab8b6ef7f48b161949f9ce6cd3b3101f71fa233ec0d234e5445` for `periphery-3.9.12-agoodkind.1-macos-arm64.zip` (it matches the digest GitHub records for the asset). `PERIPHERY_VERSION` and `PERIPHERY_SHA256` in `scripts/dead-code` move together, by hand, from the fork's release page; Dependabot doesn't see them. It is the release Cut's CI pins and the one on the mac studio's `PATH`. Checked on 2026-12-14: `peripheryapp/periphery` is archived (its last release is 3.8.0, of 2026-07-25), which is the reason for the fork here. Cut's other reason, that 3.6.0 and older report `@State` properties read only through a binding under Xcode 27, didn't show on Pillar's code: upstream 3.6.0 over the same index store differed from the pinned release only in calling the `KeychainError.status` ignore superfluous. Releases do report different code, so the script never runs another one.

**License.** Periphery: MIT (the fork's `LICENSE.md`). It runs at check time only and isn't linked into the app.

**Reopen if.** (proposed) The fork stops being maintained or `peripheryapp/periphery` is revived; the frameworks gain an importer outside the scan (an extension in another project), so their public API needs `retain_public`; or the second Release build makes the job slow enough that sharing a build with `test-ios` is worth coupling the two.
