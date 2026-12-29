# 0173. A test waits on a condition, never for a fixed time, unless time is what it proves

- **Date:** 2026-12-29
- **Source:** PILLAR-390 (goal: CI pull requests, its Done when 20: a pull request's `test-ios` under 6 minutes). It came from Kyle's question of 2026-12-29: why each of Pillar's hosted tests costs about 0.78 s on the Mac Studio's CI, against 0.026 s for Cut's on the same machines.

**Context.** The task's first comment has the table of where main's hosted bundle spent its 346 s in job 162516334361, test by test. It found three causes:

1. **Fixed sleeps written in the tests: about 110 s.** About 50 s of them waited for the mail web view's measurement to settle: `fitted()`'s 1 s, 2 s in the two "settles" tests, 0.5 and 0.3 s around a held image, 0.3 s for each odd mail, and 1 s settles after a resize. About 60 s are "nothing happens within N seconds" waits: no connection, no icon, no more heights.
2. **WebKit's own work: about 100 s.** Each test makes a new web view, so it gets a new content process, and loads a mail into it.
3. **Full-window drawing in the avatar and screenshot tests: about 100 s.** The tests draw the whole window, polled every 100 ms. `MailScreenshotTests` also sleeps 100 ms before every capture and encodes a PNG.

Pillar has about as many tests as Cut, and both run them serially. The difference is the kind of test: Cut's hosted tests are view-model tests with injected clocks, and about 200 of Pillar's draw real UI or load real WebKit. Two smaller costs were found as well:

- Every wait helper polled every 100 ms, so each wait lost about 50 ms on average after its condition held.
- 34 loops were written `for _ in 0..<N where !condition() { sleep }`. Such a loop doesn't stop when the condition holds. It skips the sleep and goes on evaluating the condition for the rest of its N rounds. That is cheap when the condition is a flag and dear when it is a store read, a reflection or a walk of the accessibility tree.

The wait before the first test (50 s on CI, 142 s locally) is not in the tests. Locally, the test host app was installed and started 135 s into the phase, and the first test ran 7 s after that.

**Choice.** For every test, hosted or a module's:

- **No fixed sleep stands in for a condition.** A test waits for what it needs, with a limit: the helper checks often, at 10 to 20 ms, and returns as soon as the condition holds. The limit is generous, 10 to 60 s, since a loaded 3-core runner is slow and a limit costs nothing when the condition holds sooner. A wait loop is a `while` loop against a deadline, never `for … where`.
- **Where the code under test settles on its own, it says so.** `MailWebPage` has a DEBUG-only `isMeasuring`, beside its `onContentProcessEnd`. It is true while a fit-and-measure pass is under way, and false once the newest pass has fitted the page and reported its height. The tests' `settles()` waits on it in place of the fixed settle times.
- **A wait that proves something doesn't happen stays a wait.** Such a test keeps its fixed time and says what it proves, unless a signal proves the same thing. This task found no such signal for any of the "no connection", "no icon" or "no more heights" waits, so they stay.
- **A delay in app code that a test would wait out is injectable,** as a clock or a duration the test sets. The app's own value is unchanged.

**What changed, and what each test asserts.** Every test asserts what it asserted before. Where a fixed settle time came before a read, the test now first expects `settles()`. That adds a check: the page reached a settled state within 30 s, where before the read happened whatever state the page was in after the fixed time.

- `MailWebViewTests`: `fitted()` (used by `aBoxTooWideForThePhoneIsCapped` and `aMailThatCappingDoesntFitIsZoomed`), `aMailLaidOutByTheViewsHeightSettles`, `aMailWithItsOwnViewportFitsAndSettles`, `theHeightShrinksWhenTheViewGetsWider`, `aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider`, `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout` and `anImagesSpaceIsHeldBeforeItLoads` wait on `settles()` in place of their settle times. The two "settles" tests still wait their 2 s to show that no more heights come. The window now starts when the page settles, where it used to start 2 s after the first height, so it covers every height after the settle.
- `OddMailTests.everyOddMailRendersInTheWebView` waits on `isMeasuring` in place of 0.3 s.
- The helpers `eventually`, `shows`, `within` and `waitUntil`, the reference web view's load, and the polls in `ThreadAvatarTests`, `MailScreenshotTests`, `AvatarSourcesTests`' `Screen`, `ContactPhotosTests` and `avatarOnScreen` check every 10 or 20 ms against a deadline, in place of every 100 ms against a count. `shows(tries:)` still looks for its whole time when the text never comes, so `aMailThatKeepsEndingTheProcessStopsLoadingAgain` still proves for 2 s that the mail never comes back. `theInboxRowsAreBlackAgainAsARealSheetStartsToGo` still captures 0.1 s into the dismissal.
- The `for … where` loops outside Compose are `while` loops. Compose's are left for the move into `ComposeFeature`: `ComposeViewTests.until()` walks the accessibility tree up to 250 times after its condition holds.

**Measured.** RESULTS

**Animations.** UIKit's animations stay on in the test host. `theInboxRowsAreBlackAgainAsARealSheetStartsToGo` asserts during a sheet's dismissal animation, and turning animations off would take that from it.

**Left for later tasks,** by cause, with the seconds of main's job 162516334361:

LEFT

**Reopen if** a test needs a fixed wait that this record doesn't allow, or a signal turns up for one of the negative waits.
