# 0133. A new behaviour is proved by a hosted test on fake data, unless it needs what only XCUITest can drive

- **Date:** 2026-12-27
- **Source:** Kyle, in the agent loop's session on 2026-12-27, wrote "Carry out those steps you suggested", in answer to this proposal: "A rule for new tests, which stops the growth. A behaviour is proved by a hosted test on fake data unless it needs what only XCUITest can drive: the system keyboard, a system sheet, a real gesture, termination and relaunch. You already chose this for the Mac app (decision 0125: hosted tests, no XCUITest)." Task PILLAR-307. Extends [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md), which chose the same for the Mac app.

**Context.** The UI tests are most of what makes `scripts/test-ios` slow, and they were growing fast. Measured on 2026-12-27:

- On the Mac Studio, 12 clean `test-ios` runs from 26 Dec 19:40 to 27 Dec 02:08 UTC took a median 33.0 minutes, and the UI tests a median 1,241 s of it.
- The UI suite grew from 86 tests to 109 in 20 hours, at about 12 s a test.
- In run 52032581760 the 107 UI tests summed to 1,308 s: `ComposeTests` 614 s for 27 tests, `InboxTests` 299 s for 37, `SignInTests` 13 s for 9. Eleven tests took 20 s or more each, 400 s together.

**Choice.** A new behaviour is proved by a hosted test on fake data, unless it needs what only XCUITest can drive:

- the system keyboard
- a sheet or alert the system presents
- a real gesture
- the app being terminated and launched again

A new UI test (in `ios/PillarUITests`) names which of the four it has, in its pull request's description. A new UI test with none of them is moved to a hosted test.

- **What a hosted test is here.** A test in `ios/PillarTests` that runs inside the app's own process, with the app as its test host, on the fakes the app already has (fake auth, fake service and fake Gmail, `UITestScenarios`) and never a real mailbox. It builds the model or the view and drives it directly: the models' tests (`Mail/MailModelTests.swift`, `Compose/ComposeModelTests.swift`), and `render(_:)` in `ViewRendering.swift`, which puts a view in a window of the host's scene so its body and those under it run. `RootViewTests.swift` builds the app's root on fake auth and mail and checks what shows, including a touch on a row during the splash's dismissal. Decision 0125 chose this for the Mac app: "Hosted tests build the app's root on the fake Gmail and drive the same models and SwiftUI views."
- **What it covers.** The existing UI tests stay as they are. The audit of them (PILLAR-308) and Kyle's answer to it decide which move or go.

**Reason.** A hosted test runs in the same process as the unit tests, and needs no simulator boot, launch or UI automation, so it should take a small fraction of a UI test's time (an estimate: the hosted tests' own time was not measured here). A UI test of the same behaviour took about 12 s on average and as much as 20 s or more for eleven of them. At the rate the suite grew, the UI tests alone would have kept adding minutes to every pull request's run. The four needs are the things a hosted test can't reach: the system's own keyboard, its sheets and alerts, a real touch and the app's whole life cycle. Everything else is the app's own models and views on fake data, which a hosted test drives.

**Alternatives.** Leaving it to each author's judgment kept the growth. A cap on the number of UI tests or on their time would be a budget check, which is its own task (PILLAR-309). Deleting UI tests now would be the audit's work (PILLAR-308).

**Limits.** The rule covers new tests only. A behaviour that none of the four covers and that no hosted test can prove is not a reason for a fifth need: it is raised to Kyle as a question.

**Reopen if.** A behaviour that none of the four covers turns up repeatedly and no hosted test can prove it (proposed); hosted tests start missing regressions that UI tests would have caught (proposed); or the audit (PILLAR-308) shows the UI suite is no longer what makes CI slow (proposed).
