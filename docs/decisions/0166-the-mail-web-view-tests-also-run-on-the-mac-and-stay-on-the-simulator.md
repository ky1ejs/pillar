# 0166. The mail web view tests also run on the Mac, and stay on the simulator

- **Date:** 2026-12-29
- **Source:** Task PILLAR-379. Kyle, in the session on 2026-12-28: "Why are we still using the sim?" and "So there no way we can skip the sim?". His answer A to PILLAR-D159 on 2026-12-29 asked for this measurement. The runs are in `docs/ci-speed.md`, section 6.

**Context.** `MailWebPageTests`, in the iPhone's hosted bundle `PillarTests`, is the slowest suite on the simulator: 155.1 s of the bundle's 350 s in main's job 162124296730. Its code is in the iPhone app target, `ios/Pillar/Mail/`. `WKWebView` exists on macOS, so the question was whether the suite can run on the Mac and prove the same things there.

**Choice.**

1. The iPhone app's four mail web view files build for macOS too. `MailWebView.swift` has the only per-platform code, in `#if os(macOS)`: the link tint from AppKit, the browser `NSWorkspace` opens, the light appearance, and a frame-change notification in place of the iPhone's content-size observation. The iPhone's code is unchanged, and the SwiftUI wrapper stays iPhone only. This is decision 0126's rule 5 for `MailWeb`, a branch in the one file, ahead of that module.
2. A macOS test bundle, `PillarMacMailTests`, builds those files with the iPhone's own `MailWebViewTests.swift`. It has no host app: the Mac app links only `PillarStore`, and a hosted bundle that linked the other modules put a second copy of `PillarStore` in the app's process. The Mac app's sandbox also refused the tests' loopback listeners and the kill of WebKit's content process. `scripts/test-mac` runs the bundle with Xcode's `xctest`, which runs Swift Testing's tests, after `PillarMacTests`.
3. A test that the Mac can't build or doesn't pass is in `#if os(iOS)`, with the reason beside it. Nothing leaves the simulator: the iPhone runs every test it ran before.
4. The bundle's window sets overlay scroll bars for its own process (`AppleShowScrollBars` set to `WhenScrolling`, in the argument domain), as the iPhone's scroll indicators take none of the page's width. macOS otherwise picks the style by the pointing device. CI's VM has no trackpad, so it shows scroll bars that are always visible, and the vertical one takes 17 of the page's 390 points while the web view is shorter than its mail.
5. `scripts/ci-changed` selects `mac` as well as `ios` for the files the bundle builds, so `test-mac` runs whenever they change.

**Why.**

- Locally, on the Mac Studio's host at `efcdf73`, the Mac ran 58 of the 5 suites' 64 tests, 107 of their 125 cases. All passed, in 82.7 s, against the simulator's 155.1 s for the same suites. The first test started about 1 s after the step began. On the simulator, the boot took 39 s and the first hosted test started 105 s into the unit phase.
- On the Mac Studio's CI VM, in the pull request's first `test-mac` job (run 52428714559, job 162182610294, at `871991b`), the same 58 tests ran in 97.6 s, against 166.3 s for `MailWebPageTests` on the simulator in the same run's `test-ios` (job 162182610266). The first test started 1 to 4 s after the step began, with no boot. 55 passed and 3 failed, with 15 issues: `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout`, `anImageThatLoadsLaterUndoesTheCaps` (both cases) and `anImagesSpaceIsHeldBeforeItLoads` (6 of 11 cases). Each found the page 17 points narrower than 390: the scroll bars of choice 4. With `AppleShowScrollBars` set to `Always` in the test process alone, the host fails the same 3 tests with the same 15 issues, and with choice 4 all 58 pass, in 87.5 s. Nothing failed for what the VM lacks: windows ordered front and web views loaded and laid out in the VM's own session and graphics, on 6 cores and 8 GB.
- That failure belongs with criterion 3's finding: a pass on the Mac depends on settings of the Mac's own, such as its scroll bars, that the iPhone doesn't have. The host pins the one the VM showed. Another may differ on another Mac.
- The Mac's pass proves the iPhone's behaviour only where the Mac runs the same code and asserts the same thing:
  - The **logic, loading, process-end and fixed-height tests** run the same Swift and the same scripts, with the same assertions. That is 42 tests and 63 cases, 53.5 s on the simulator. For all but the logic tests, 0.8 s, what differs is WebKit's build: macOS's, not the iPhone's. FR-25's privacy guarantee rests on the iPhone's WebKit.
  - The **viewport, zoom and capping tests** prove nothing on the Mac. macOS's WebKit ignores `<meta name="viewport">`, so a test that the app's viewport beats the mail's passes there whatever the app's script does. Two cases of `aMailThatCappingDoesntFitIsZoomed` fail on the Mac: a box under a fixed height stays capped. That is 54.8 s on the simulator.
  - The **resize tests** run the Mac's frame-change trigger, not the iPhone's content-size observation, so they don't test the iPhone's code. That is 14.3 s.
  - The **sender-layout tests** compare the app's page with an ordinary web view on the same platform. On the Mac the gap under the scaled banner in `aMailKeepsItsSendersSpacing` is 1.05 points off, over the test's 1 point. `linksTakeTheAppsTintUnlessTheMailColoursThem` needs the app's asset catalogue, which a bundle with no host doesn't have. That is 23.8 s.
  - **Quick Look and the SwiftUI wrapper** are iPhone only: 8.8 s.
- So nothing moves in this change. Without WebKit, only 0.8 s would. The 53.5 s that runs the same app code could move if Kyle accepts macOS's WebKit as a stand-in for the iPhone's. Even then the simulator stays: section 6's table finds about 267 s of the hosted bundle testing the iPhone's own views and WebKit layout. The boot and the wait before the first test stay as long as any hosted test does.
- Decision 0126 says each module's tests run on the Mac with no simulator. For `MailWeb` (PILLAR-272) that is not enough: its viewport, resize and sender-layout tests also need a run on iOS.

**Alternatives.**

- Hosted in the Mac app, as `PillarMacTests` is: two copies of `PillarStore` in one process ("This may cause spurious casting failures"), and 14 tests failed on the sandbox, measured: the listeners got `Operation not permitted` and the content process's kill failed. In that run the tint test passed, since the app's asset catalogue was there.
- SwiftPM's `swiftpm-testing-helper`, which `scripts/test-modules` uses: it runs no test from an Xcode-built bundle. It found none and exited 0.
- A copy of the web view code for the Mac: the tests would test the copy.
- Removing the 42 same-code tests from the simulator now: decided against above. It needs Kyle's yes on the stand-in.

**Cost.** `test-mac` runs about 100 s longer: 84 s locally for the step, 99 s in the VM's job 162182610294. `PillarMacMailTests` shows a borderless window for each web view while it runs.

**Reopen if.** Kyle says macOS's WebKit may stand in for the iPhone's for FR-25, which moves the 42 tests off the simulator. Or `MailWeb` moves into its module (PILLAR-272), and its tests take this bundle's place. Or the Mac app renders mail, and these become its own tests (proposed). Or `test-mac`'s extra time costs more in the Studio's queue than the Mac's own coverage is worth (proposed).
