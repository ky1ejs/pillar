# 0167. Bug report redaction is a seam in `PillarUI` that the iPhone app must install

- **Date:** 2026-12-28
- **Source:** Orca task PILLAR-268, which moves the brand into `PillarUI` and asks for a seam so shared views can use `redactedMail()` without linking Bugger. The choices are the task author's, not Kyle's. Follows the graph in [0126](0126-the-apps-code-lives-in-one-local-swift-package-of-13-modules.md), and keeps what [0041](0041-bugger-screenshots-go-to-orca.md) and [0047](0047-mail-views-are-blacked-out-in-bug-report-screenshots.md) decide.

**Context.** `redactedMail()` marked a view with Bugger's `buggerRedacted()`, and Bugger builds only for iOS. Views that show mail are moving into modules the Mac app links too (PILLAR-372 and 373), so the modifier can't name Bugger.

**Choice.** `PillarUI` declares `redactedMail()`, `mailIsCovered` and a `MailRedactor` (a closure that makes the mark), held in the environment as `mailRedactor`. With none installed, as in the Mac app, `redactedMail()` adds nothing. The iPhone app's `Reporting/MailRedaction.swift` makes the Bugger one, and `PillarApp` installs it once, above `RootView`, with `installsMailRedaction()`. `onSheetCovering` and `redactNativeSearch` stay in the app: the first is a UIKit view controller.

**The app can't start without it.** An environment value has no default that can be Bugger's, and a missing one would leave every mail view unmarked with nothing to show it. `RootView` calls `requireMailRedaction` as it appears, which is a `preconditionFailure` when no redactor is installed, in Release too. So the launch check (`scripts/check-ios-launch`, which launches the Release build) and every UI test fail at once if the install goes. A hosted test checks the function with a recording `fail`.

**What the environment reaches.** SwiftUI gives a sheet its presenter's environment, so the root's install covers compose, Settings, the snooze picker and an attachment's preview, which are all sheets, and every view in the main window's tree, `redactNativeSearch`'s background included. It doesn't reach a view in a window of its own or one a UIKit controller hosts; nothing in the app is one, except what the tests host in their own windows, which call `installsMailRedaction()`. A new view of that kind installs it again. `MailRedactionInstallTests` checks a sheet gets it and a window of its own doesn't.

**Reopen if.** A view that shows mail is hosted outside the root's tree, or a second platform wants a mark of its own.

**CI.** `SplashLayoutTests` reads the app's `LaunchMark.svg` and `Background` colour set, outside the package, so `scripts/ci-modules` lists both in `RUN_ALL` and a change to either runs every module's tests (decision 0165).
