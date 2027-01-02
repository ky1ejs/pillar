# 0196. The mail web view's tests run on both WebKits, from one folder

- **Date:** 2027-01-02
- **Source:** Task PILLAR-272, which moves the mail web view into `MailWeb` for both apps and asks where its tests run. The choice is the task author's, not Kyle's. Kyle's answer B to PILLAR-D160 holds: macOS's WebKit doesn't stand in for the iPhone's.
- **Supersedes:** [0166](0166-the-mail-web-view-tests-run-on-the-mac-only-when-asked-and-stay-on-the-simulator.md)'s choices 1 to 3 and 5. Its choice 4 holds, and so does its "Reopen if": "`MailWeb` moves into its module (PILLAR-272), and its tests take this bundle's place."

**Context.** 0166 kept the web view's tests off the Mac unless asked, because "no Mac target ships" the web view. The Mac app is about to show mail (PILLAR-273). What keeps a sender from learning that a mail was opened (FR-25) then rests on macOS's WebKit for the Mac's reader, as it rests on the iPhone's for the iPhone's.

**Choice.**

1. The tests that load a mail in WebKit are in `ios/Modules/Tests/MailWebTests/Page/`. `scripts/test-modules` runs them on the Mac's WebKit, with no app. `PillarTests` compiles the same folder and runs them on the iPhone's. They are `MailWeb`'s own tests in both places, so both use `@testable import MailWeb`, and nothing of the web view is public for a test but `KeptMailPages.messageIDs`, in Debug builds, as in 0177.
2. Nothing leaves the simulator. A test only one platform can run is in an `#if os`, with the reason.
3. No test signals a process on the Mac. The tests that end WebKit's content process do it with SIGKILL, on the simulator only. On the Mac, one tells the page that its process ended.
4. `PillarMacMailTests`, its scheme and `scripts/test-mac --mail-web` are gone.
5. The Mac app's own behaviour is in `ios/PillarMacTests/MailWebViewTests.swift`, in the app: the SwiftUI view in a scroll view, its height at two widths, a click on a link, the menu and a page kept.

**What differs on the Mac,** in `MailWebView+macOS.swift`:

- **Scroll bars.** Where macOS always shows them, as with a mouse, the page's took 17 points of its width while the view was still shorter than its mail. A mail of 20 paragraphs was measured 1,229 points tall instead of 1,049, and the view stayed that tall. A style sheet of the page's own, which leaves the mail's markup alone, now turns them off. So the tests need no scroll bar setting of their own (0166, choice 5).
- **Scrolling.** WebKit takes the wheel, and the keys that scroll, for a page that has nothing to scroll up or down. The view passes them on to what is around it. A gesture that begins clearly sideways over a box that scrolls sideways, as around a wide table or code block, stays with the page, through its slant and its momentum. A box that scrolls up and down doesn't take the wheel.
- **The menu.** "Download Linked File" asked the sender's server for the file with the rule list in place, measured with a listener. It is taken out, with the items that do nothing in a mail: Reload, the two "in New Window" items, "Download Image" and "Copy Link with Highlight".
- **A force click.** `allowsLinkPreview` is off, since a force click on a link asks Quick Look for a preview of the sender's page. WebKit then takes no force click at all, so one on a word no longer looks it up: the menu's Look Up does.

**Measured,** on the Mac Studio's host, shared with other sessions and CI (load 20 to 40). `MailWebTests` ran ten times, five with overlay scroll bars and five with `AppleShowScrollBars` set to `Always`, as CI's VM has them by itself. All ten passed, 88 tests in 37.4 to 40.9 s, with no runtime warning. It had 30 tests, in under a second, before.

**Cost.** About 40 s more in each run of `scripts/test-modules` that includes `MailWebTests`: every `test-mac`, and a `test-ios` whose change touches `MailWeb`, `PillarSync` or `PillarStore` (0165). Before, a change could break the Mac's build of the web view unseen.

**Alternatives.**

- The tests on the simulator alone, and the hosted test alone for the Mac: the Mac's blocking of remote content would rest on one fixture.
- On the Mac alone: Kyle declined it (PILLAR-D160 B).
- `MailWebPage` public in Debug builds, so that the tests could stay in the app's: it would publish the page's whole inside for them.

**Reopen if.** A test of a page fails on the Mac for a reason of the Mac's own often enough to turn other pull requests red. Or the 40 s is the longest step of a pull request's CI (proposed).
