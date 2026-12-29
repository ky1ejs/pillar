# 0176. A test waits on a condition, never for a fixed time, unless time is what it proves

- **Date:** 2026-12-29
- **Source:** PILLAR-390 (goal: CI pull requests, its Done when 20: a pull request's `test-ios` under 6 minutes). It came from Kyle's question of 2026-12-29: why each of Pillar's hosted tests costs about 0.78 s on the Mac Studio's CI, against 0.026 s for Cut's on the same machines.

**Context.** The task's first comment measured where main's hosted bundle spent its 346 s in job 162516334361, test by test. `docs/ci-speed.md`, section 7.1, has its table of the 40 slowest tests, with the cause of each and their times after this change. It found three causes:

1. **Fixed sleeps written in the tests: about 110 s.** About 50 s of them waited for the mail web view's measurement to settle: `fitted()`'s 1 s, 2 s in the two "settles" tests, 0.5 and 0.3 s around a held image, 0.3 s for each odd mail, and 1 s settles after a resize. About 60 s are "nothing happens within N seconds" waits: no connection, no icon, no more heights.
2. **WebKit's own work: about 100 s.** Each test makes a new web view, so it gets a new content process, and loads a mail into it.
3. **Full-window drawing in the avatar and screenshot tests: about 100 s.** The tests draw the whole window, polled every 100 ms. `MailScreenshotTests` also sleeps 100 ms before every capture and encodes a PNG.

Pillar has about as many tests as Cut, and both run them serially. The difference is the kind of test: Cut's hosted tests are view-model tests with injected clocks, and about 200 of Pillar's draw real UI or load real WebKit. Two smaller costs were found as well:

- Every wait helper polled every 100 ms, so each wait lost about 50 ms on average after its condition held.
- 34 loops were written `for _ in 0..<N where !condition() { sleep }`. Such a loop doesn't stop when the condition holds. It skips the sleep and goes on evaluating the condition for the rest of its N rounds. That is cheap when the condition is a flag and dear when it is a store read, a reflection or a walk of the accessibility tree.

The wait before the first test (50 s on CI, 142 s locally) is not in the tests. Locally, the test host app was installed and started 135 s into the phase, and the first test ran 7 s after that.

**Choice.** For every test, hosted or a module's:

- **No fixed sleep stands in for a condition.** A test waits for what it needs, with a limit: the helper checks often, at 10 to 20 ms, and returns as soon as the condition holds. The limit is generous, 10 to 60 s, since a loaded 3-core runner is slow and a limit costs nothing when the condition holds sooner. A wait loop is a `while` loop against a deadline, never `for … where`.
- **Where the code under test settles on its own, it says so.** `MailWebPage` has a DEBUG-only `isMeasuring`, beside its `onContentProcessEnd`. It is true while a fit-and-measure pass is under way, and while a pass that gave up on a viewport that never matched the view still owes the page a fit, which the next content change makes. It is false once the newest pass has fitted the page and reported its height, or has given up a second time at the same width, when the page keeps its zoom until the width changes. The tests' `settles()` waits on it in place of the fixed settle times.
- **A wait that proves something doesn't happen stays a wait.** Such a test keeps its fixed time and says what it proves, unless a signal proves the same thing. This task found no such signal for any of the "no connection", "no icon" or "no more heights" waits, so they stay.
- **A check that something doesn't happen never rides on a quicker poll.** Where a poll stops on one thing and the test then checks that another didn't happen, the check waits on the signal that what could make it happen has ended, such as the avatars' lookups having all ended (`isIdle` in `AvatarDrawing.swift`), or, where nothing reports that, keeps a fixed time at least as long as the old poll's interval, with a comment.
- **A delay in app code that a test would wait out is injectable,** as a clock or a duration the test sets. The app's own value is unchanged.

**What changed, and what each test asserts.** Every test asserts what it asserted before. Where a fixed settle time came before a read, the test now first expects `settles()`. That adds a check: the page reached a settled state within 30 s, where before the read happened whatever state the page was in after the fixed time.

- `MailWebViewTests`: `fitted()` (used by `aBoxTooWideForThePhoneIsCapped` and `aMailThatCappingDoesntFitIsZoomed`), `aMailLaidOutByTheViewsHeightSettles`, `aMailWithItsOwnViewportFitsAndSettles`, `theHeightShrinksWhenTheViewGetsWider`, `aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider`, `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout` and `anImagesSpaceIsHeldBeforeItLoads` wait on `settles()` in place of their settle times. The two "settles" tests still wait their 2 s to show that no more heights come. The window now starts when the page settles, where it used to start 2 s after the first height, so it covers every height after the settle.
- `OddMailTests.everyOddMailRendersInTheWebView` waits on `isMeasuring` in place of 0.3 s. Before it checks the scroll view's width, it also waits for that width to catch up with the page ("Measured", below).
- The helpers `eventually`, `shows`, `within` and `waitUntil`, the reference web view's load, and the polls in `ThreadAvatarTests`, `MailScreenshotTests`, `AvatarSourcesTests`' `Screen`, `ContactPhotosTests` and `avatarOnScreen` check every 10 or 20 ms against a deadline, in place of every 100 ms against a count. `shows(tries:)` still looks for its whole time when the text never comes, so `aMailThatKeepsEndingTheProcessStopsLoadingAgain` still proves for 2 s that the mail never comes back. `theInboxRowsAreBlackAgainAsARealSheetStartsToGo` still captures 0.1 s into the dismissal.
- A quicker poll gives a check made right after it less time for something wrong to show. Every caller of the polls above was read for an assertion that something doesn't happen or show. Most check the same drawing the poll stopped on, are held by a gate the test opens later, already wait a fixed time after the poll, or come after a signal that what they guard has ended (`BugReportingTests`' one request: the stub queues each note before it answers). Eight checks in four tests didn't, and now wait for a signal, a fixed 100 ms, the old interval, or both:
  - `ThreadAvatarTests.onlyAMessageThatPassedShowsItsDomainsIcon`: the first drawing is taken once every message's initials are drawn, not only once the site is asked, so it can't come before the headers are laid out. After the relaunch, "no second request" waits 100 ms for the open to start its walk, which nothing reports when it asks nothing, then for the icons to be idle.
  - `ThreadAvatarTests.anAddressInsideAnAddressBorrowsNoIcon` (2 cases): "no company icon" waits for the icons to be idle, so the walk's answer is stored and the avatar told of any icon, then 100 ms for the avatar's read of the disk, which reports nothing, then draws again.
  - `AvatarSourcesTests.aCompanysPublishedLogoShows`: the `forged` shot's "no logo" and "no request to tidewell", and the `forged-again` shot's "no logo", wait 100 ms for the open to start whatever it starts, then for the icons to be idle, then draw again.
  - `MailImagesTests.anImageShowsWhenItArrivesWithoutAReload`: "the same document, one fetch" waits 100 ms after the image shows for a reload to start.
- The `for … where` loops outside Compose are `while` loops, in `ios/PillarTests`, `ios/PillarMacTests` and `ios/Modules`. Compose's are left for the move into `ComposeFeature`: `ComposeViewTests.until()` walks the accessibility tree up to 250 times after its condition holds.

**Measured.** All runs are local `scripts/test-ios --no-ui` runs on the Mac Studio's host, iPhone 18 Pro on iOS 27.0, with the host shared with other sessions. The baseline ran at `9246161`, before the change. Runs A, B and C ran with the change merged with main at `d68d3f9`, which had moved compose's model tests into `ComposeFeature`. Over the 289 hosted tests that both sides ran, the time went from 348.9 s to 277.6 s, 71 s less. The whole hosted bundle went from 354 s to 278, 276 and 292 s in runs A, B and C, which all passed (run C at a host load of up to 124). The tests that gained most:

| Test (cases) | before | after |
|---|---|---|
| `aMailThatCappingDoesntFitIsZoomed` (12) | 18.3 | 5.1 |
| `anImagesSpaceIsHeldBeforeItLoads` (11) | 17.6 | 8.0 |
| `aMailWithItsOwnViewportFitsAndSettles` (4) | 18.2 | 9.8 |
| `everyOddMailRendersInTheWebView` (21) | 16.4 | 10.1 |
| `aBoxTooWideForThePhoneIsCapped` (5) | 7.9 | 2.1 |
| `everyAvatarFollowsContactsThatChangeSeveralTimesInAFrame` (3) | 15.3 | 10.0 |
| `aMailLaidOutByTheViewsHeightSettles` (2) | 9.1 | 5.3 |
| `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout` | 2.8 | 0.5 |
| `aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider` | 2.6 | 0.5 |
| `theHeightShrinksWhenTheViewGetsWider` | 2.6 | 0.5 |

`MailWebViewTests.swift`'s tests went from 155.7 s to 103.2 s. The modules' tests took 107 s before, and 93, 106 and 98 s after: the loops changed there are cheap, and the difference is within the host's noise.

One settle time was waiting for more than the measurement. In `everyOddMailRendersInTheWebView`, the web view's scroll view takes a new zoom's content size a frame or more after the page has it, so fixtures 16 and 19 failed when only `isMeasuring` was waited on. The test now waits until the scroll view's width is the page's own width at its zoom, or the view's where that is wider, and then checks it against the view as before.

**Animations.** UIKit's animations stay on in the test host. `theInboxRowsAreBlackAgainAsARealSheetStartsToGo` asserts during a sheet's dismissal animation, and turning animations off would take that from it.

**Left for later tasks,** by cause, with the seconds of main's job 162516334361:

| Cause | About | What it would take |
|---|---|---|
| Negative waits ("nothing happens within N s") | 55 s hosted: about 30 s in `MailWebViewTests` (no connection, no more heights, Quick Look's 3 s), 25 s in the avatar suites (no icon, still initials) | A signal that the thing would have happened by now. For a connection: a control request the page makes after the one under test, if WebKit's order can be shown. For an icon: the lookup's own end, where the app reports one. Each needs its own task, since the proof is the test's |
| The fixed 100 ms kept after a quicker poll (above) | 0.6 s hosted, in five places | The same as the negative waits: a signal that the thread's open has started nothing, or that the avatar's read of the disk has found nothing. Neither `MailModel.recordOpenedDomains` nor `AvatarView` reports that now |
| A new web view and content process for every test | about 100 s hosted, in `MailWebViewTests`, `OddMailTests` and `MailImagesTests` | One web view shared across a suite's tests where they don't need a fresh one. The content-process tests (`theMailLoadsAgain…`, `aMailThatKeepsEnding…` twice, `aLongOpenMail…`, `reopeningTheThread…`) and the tests that count heights from a first load do need a fresh one |
| Full-window drawing | about 90 s hosted, in the avatar and screenshot suites | Drawing the avatar's own view, not the 390×844 window, and attaching PNGs only on a failure |
| Compose's `for … where` loops and `type()`'s 250 ms | a few seconds, in `ComposeViewTests` and `ComposeFeatureTests` | The same change as here, in compose's own task |
| Before the first hosted test | 50 s on CI, 134 to 142 s locally | Not the tests. The host app is installed 135 s into the phase locally, and the first test runs 7 s after that. On CI the simulator isn't slimmed (decision 0163, homelab issue 253) |
| The modules' three longest tests | about 70 s of the modules' 90 s: `CompanyLogoFileTests` 16 s (real work against a limit), `PillarStoreTests`' performance tests 7 to 16 s each, `SnoozeTests.refreshesOverdueReturnAfterGmailFailsWithoutAnotherSync` 14 s (a return 2 s off on the wall clock and `GmailClient`'s real retry backoff) | For the snooze test, an injectable clock and retry policy in `PillarSync`. For the others, smaller fixtures that still prove the limit, or a run of their own |

**Reopen if** a test needs a fixed wait that this record doesn't allow, or a signal turns up for one of the negative waits.
