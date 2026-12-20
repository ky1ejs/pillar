# 0065. Warnings from the app's build and tests fail `scripts/test-ios`, after every test has run

- **Date:** 2026-12-20
- **Source:** Kyle, 2026-12-20: CI's `test-ios` job printed a page of warnings on a passing run, and "these should error the test action run after it's finished, forcing the agent to resolve it", by default.

**Context.** On run 50620308971, `test-ios` passed with three kinds of warning in its log:

- Compiler warnings in the app's code. `AppSession`'s conformance to `AccessTokenProvider`, a `Sendable` protocol, was declared in `PillarApp.swift`, but Swift accepts a `Sendable` conformance only in the class's own file and will make this an error in a later language mode. `MailWebViewTests`' `Host` used UIKit's main-actor API from a class with no actor of its own, because its `@MainActor` had ended up on the class above it.
- SwiftUI runtime warnings, which the unit tests recorded: "Accessing State's value outside of being installed on a View". Tests that read a view's `.body` themselves run that body outside any view, where its `@State` and `@Environment` aren't installed.
- Thread Performance Checker priority inversions, in the search index fill's tests and at launch in UI tests with stored mail. GRDB's queues run at `.userInitiated`, but its async `read` and `write` take and give back a pooled connection at the calling task's priority. The fill ran from a `.utility` task, and the tests at the default priority, so a read at a higher priority could wait on that lower one for a connection. GRDB's maintainer gives this cause in groue/GRDB.swift#1234 and #1476.

Nothing failed on any of them, so they piled up unread.

**Choice.**

- `scripts/check-ios-warnings` lists every compiler warning at a file in the repo, from xcodebuild's own output, with a line and column or, for a warning about a whole file such as an asset catalog's, Info.plist's or the project's, without, and every runtime warning the tests recorded, from the result bundles. It exits 1 if there are any. It doesn't count warnings in the Swift packages under `ios/build/`, which are the packages' to fix, or warnings with no file from Xcode's own tools, such as the App Intents metadata step.
- `scripts/test-ios` runs it last: after the unit and UI tests and the Release launch check. Every test still runs, and one run lists every warning. A run whose tests or launch failed lists its warnings too and exits with that failure's status. It reads the tests' Debug build and the launch check's Release build.
- An incremental build doesn't print the warnings of a file it doesn't compile again. So the check writes the files that had a warning to `ios/build/warned-files.txt`, and the next run touches them, and each file inside a listed folder such as an asset catalog, before it builds. The tests' build adds its files to the list as soon as it ends, so a run stopped during the tests still leaves them. A warning keeps failing runs until it is fixed, even with DerivedData left from the run that found it. CI saves its build cache only from a passing run, so a cache never holds a build whose warnings were never shown.
- The warnings found are fixed: the conformance moves to `AppSession.swift`, `Host` gets its `@MainActor`, tests render views in a window (`render(_:)` in `PillarTests/ViewRendering.swift`) instead of reading `.body`, `MailStore.fillSearchIndex` runs its batches in a task at `.userInitiated` whoever calls it, and the fill's tests call the store from a task at that priority (`atStorePriority`).
- No workflow changes: `ci.yml` already runs `scripts/test-ios`, and its exit status fails the job.

**Reason.** A warning nobody has to read is one nobody fixes, and an agent reads only what fails. Failing after the tests, not at the first warning, gives one list per run. `SWIFT_TREAT_WARNINGS_AS_ERRORS` was the other way. It stops the build at the first file with a warning, so no test runs, and it doesn't cover the runtime warnings at all.

**Turning one off.** Fix the warning. If one can't be fixed in this repo, such as a runtime warning raised inside a dependency that no change to the calling code avoids, the departure is Kyle's to approve and goes in a new decision record that names the warning. The check has no allow list yet, so that record adds the one entry it needs.

**Reopen if.** A runtime warning turns out to come and go between runs of the same code, so that it fails runs at random (proposed): it would need an allow list or a retry, recorded as above.
