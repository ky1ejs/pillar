# 0183. The mail web view tests share a web view where a new one proves nothing

- **Date:** 2026-12-30
- **Source:** PILLAR-401 (goal: CI pull requests, its Done when 20: a pull request's `test-ios` under 6 minutes). Follows [0176](0176-a-test-waits-on-a-condition-never-a-fixed-time-unless-time-is-the-proof.md), which left "a new web view and content process for every test" as about 100 s of the hosted tests. The choice is the task author's, not Kyle's.

**Context.** The task's first comment measured it before any change. A throwaway probe test, run locally on iPhone 18 Pro on iOS 27.0, timed a new web view to its first loaded page against a load into one already made:

| What | ms |
|---|---|
| A new `MailWebPage` and window, first load of a 10-paragraph mail, settled | 847 to 886 |
| The same mail loaded again into one `MailWebPage`, settled | 10.1 to 10.6 |
| A plain `WKWebView`'s first load: new data store, shared data store, shared configuration | 416, 418, 414 (805 in a second probe) |
| A plain view with each of `MailWebPage`'s settings alone | 789 to 809, as with none |

Every new view got its own content process: 12 for 12 in each variant, and 1 for 12 loads into one page. So the cost is WebKit's new content process. `MailWebPage`'s settings don't add to it, and a shared configuration, data store or process pool doesn't avoid it (`WKProcessPool` has no effect since iOS 15). Reusing the view is the only lever. `MailWebPageTests` made 129 views that load a page. `KeptMailPagesTests` made about 16, `MailImagesTests` 11, and `everyOddMailRendersInTheWebView` one per HTML fixture.

**Choice.**

1. **`MailWebPageTests` shares a page where a new one proves nothing.** It keeps one `MailWebPage(open: { _ in })` and one with `trackers: TrackerHosts([])`, and its tests take them with `Self.page(.plain)` and `Self.page(.noTrackers)` in place of a new page. 70 of the 129 views now come from them: 49 plain and 21 with no tracker list. The plain reference view that `reference(_:in:)` lays markup out in, "as Safari lays it out", stays new for each call (point 6); it now waits on its own navigation's end.
2. **The reset puts a page back as `init` left it.** `MailWebPage.resetForNextTest()`, in `#if DEBUG`, clears every callback (`onHeight`, `onGiveUp`, `onContentProcessEnd`, the owner and a kept page's), turns the image check back on and stops any load. It empties the data store (cookies, storage and WebKit's memory cache) and loads a blank document, so the last mail's DOM, viewport, rule lists and scripts go and a load still under way ends with it. Last, it forgets what the page knew of its last load (its mail, height, opening scale, reload count, measured width and owed fit) and sets the zoom, the scroll view's zoom and offset to a new page's. The test helper takes the view out of its window and sets its frame, as for a new page. It hands the page over only once it has settled, isn't loading, has a content process and is still its own view's delegate. Otherwise it drops it for a new one.
3. **The reset is tested.** `aSharedPageIsResetForTheNextTest` leaves a shared page zoomed out on a wide mail in a view 200 points wide, with a load under way on an image that never answers, the image check off, a cookie in its data store, a mark in its document, the scroll view zoomed and scrolled, and each callback set to record an issue if called again. Taken again it must be the same page with none of that left. A mail loaded into it must give the same height, zoom, layout viewport, content width, frame, viewport tags and scroll view as the same mail in a new page, no height before its load, and the same height and zoom once the view narrows.
4. **A test keeps a new page when the new page is part of its proof,** with the reason beside it:
   - It ends the page's content process: `aReloadIssuesNewTokens`, `theMailLoadsAgainWhenTheContentProcessEnds`, `aMailThatKeepsEndingTheProcessStopsLoadingAgain`, `aLongOpenMailRegainsItsReloadBudget`, `reopeningTheThreadResetsTheReloadCount`, and `aMailThatKeepsEndingTheProcessShowsAsText` through `MailWebView`.
   - It counts heights from a page's first load: `aMailLaidOutByTheViewsHeightSettles` and `aMailWithItsOwnViewportFitsAndSettles`.
   - It needs an input a page takes only at init: images, a fetcher, a remote image cache, fetch slots, a clock, its own `open`, or a tracker list that names a host. Several of these prove something across two or three pages.
   - It reads a new page's settings: `theWebViewKeepsNothingAndRunsNoScript`, which loads nothing.
   - `remoteContentIsBlocked`'s control view, and SwiftUI's `MailWebView` in `theFooterAppearsAtTheMeasuredHeightBeforeAStalledImageFinishes`, make their own.
5. **The other suites keep a new view each.** `KeptMailPagesTests` tests the pages themselves: which page comes back, and when. `MailImagesTests` and `everyOddMailRendersInTheWebView` bind their images at init, and a `cid:` URL is the same in every test. A shared view there would need a Debug hook to swap a page's images, and would risk WebKit's memory cache serving one test's image to the next.
6. **The reference view stays new.** The pull request first shared it too, emptied before each call. The review asked for that reset's test, and the test showed no reset brings it back: a plain web view that has shown a page lays the next one out from what it showed before. A mail with no viewport tag, `plainNotification` among them, came out in a 1560 by 244 viewport with its paragraphs 964 wide and 27 tall after the suite's earlier tests, or in a 78 by 12 one after the test's own, where a new view lays it out 374 wide and 20 tall before it has a viewport at all. The four tests that compare with it passed either way, but they would have been comparing with a layout no new view gives. A new view for each of its 10 calls is the price.

**What changed in each test.** Every changed test asserts what it asserted before. The page it loads into is a shared one, reset, in place of a new one, and nothing else in it changed: `theWebViewIsAsTallAsTheMail`, `theWebViewIsAsTallAsAMailEndingIn`, `theHeightShrinksWhenTheViewGetsWider`, `aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider`, `theParsedMailsViewportIsRestored`, `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout`, `aBoxTooWideForThePhoneIsCapped` and `aMailThatCappingDoesntFitIsZoomed` (through `fitted`), `aMailCantHideFromTheHeight`, `anImageHostThatNeverAnswersHoldsUpNothing`, `aMailsBodyKeepsWebKitsMargin`, both `sizingAnImage…`, `aMailWithNoFontShowsInTheSystemFont` and `linksTakeTheAppsTintUnlessTheMailColoursThem` (`.plain`). Also `misnestedPixelsMakeNoConnection`, `withTheCheckOffNothingRemoteLoads`, `aMailsOwnSchemeURLsLoadNothing`, `sizesAreReadAsWebKitReadsThem`, `aMailCantSteerTheCheck` and `httpsImagesLoadAndLikelyTrackingPixelsDont`'s control page (`.noTrackers`). The tests that compare with the reference view (`aMailKeepsItsSendersSpacing`, `aMailsBodyKeepsWebKitsMargin`, `anImagesSpaceIsHeldBeforeItLoads`, `anImageSizedByTheMailsStyleFillsItsBox`) compare with a new one, as before.

**Measured.** Local `scripts/test-ios --no-ui` runs on the Mac Studio's host, iPhone 18 Pro on iOS 27.0, with the host shared with other sessions (load 20 to 170). The baseline ran at `e75b6af`. Runs A, B and C ran with the change merged with main at `2ee1a9b`, which had added `SearchResultsViewTests`, so totals are over the 287 tests both sides ran (286 in run A, where one test's log line came garbled):

| | Baseline | A | B | C |
|---|---|---|---|---|
| `MailWebPageTests` (48 tests, and the new one after) | 101.2 | 72.4 | 73.8 | 70.2 |
| The 24 changed tests | 53.1 | 23.1 | 23.9 | 22.6 |
| The 287 tests both sides ran | 290.6 | 261.6 | 262.3 | 253.8 |

The cut is about 30 s locally, in the changed tests themselves, less than the probe's 0.85 s for each of 80 views would give: in the suite a new view cost about 0.37 s. On the Mac Studio's CI, where the suite took 1.16 times its local time in job 162852658606, that projects to about 35 s.

Measured on the Mac Studio, one `test-ios` run each side: job 163131906446 ran the change, at `eee151c6`; 162852658606 (2026-12-29) and main's 163184789692 (`fc3e21cd`, 2026-12-30) ran the old tests. The sums are of the log's "unit test passed" lines, a parameterized test over its cases:

| Seconds | Before 162852658606 | Main 163184789692 | After 163131906446 | After against main |
|---|---|---|---|---|
| `MailWebPageTests`, the log's suite time | 117.5 | 104.4 | 77.4 | -27.0 |
| The 24 changed tests, sum | 62.74 | 54.66 | 25.04 | -29.6 |
| The 256 unchanged tests all three ran, sum | 280.2 | 250.1 | 276.9 | +26.8 |
| Hosted bundle, wall | 357.0 (302 tests) | 350.6 (305) | 334.3 (296) | -16.4, 9 fewer tests |

So the 24 changed tests fell 29.6 s against main's newer job and 37.7 s against the older one, and the suite 27.0 and 40.1 s: about the projection. One run each side can't show what the hosted bundle's total gained. The unchanged tests alone moved by 26.8 s between the newer job and the after job, and main's jobs vary by 100 s, so the bundle's wall time from one run a side proves nothing either way; the 24 tests' sums are the measure. These runs, local and on the Studio, also shared the reference view, which is new again since (point 6): its 10 calls are in four of the 24 tests. Each changed test also passed run alone, and the whole suite on macOS (`scripts/test-mac --mail-web`, with a fix for an unrelated build failure on main applied only for that run; see the pull request).

**Left for later tasks,** with main's seconds in job 162852658606:

| What | About | What it would take |
|---|---|---|
| `anImagesSpaceIsHeldBeforeItLoads`, `everyOddMailRendersInTheWebView`, `MailImagesTests`: views made for their images | 11, 17 and 11 views, about 14 s on CI | A Debug hook that gives a page new images between loads, and a reset that also proves no `cid:` image comes from WebKit's memory cache. `everyOddMailRendersInTheWebView` also syncs a store from the fake Gmail for each of its 21 cases |
| `KeptMailPagesTests` | 27 s on CI | Not views: `openingAMailAgainShowsItsImageAtOnce` waits 2 s of fixed time for each of its 4 cases (a push to finish, and "nothing goes with it"), with navigation animations. The pages are its subject, so they stay new |
| Negative waits in `MailWebPageTests` | about 30 s | As 0176 says: a signal that a connection would have been made by now |

**Reopen if** a test that takes a shared page fails only after another test, or the reset's test fails: the reset has missed some state, and the tests that took it go back to a new page until it is found. A shared page that fails the hand-over is dropped for a new one without failing the test, and the test log says so (`MailWebPageTests: the shared plain page was dropped for a new one: it was still loading`): a run with such lines has lost some of this saving, and says why.
