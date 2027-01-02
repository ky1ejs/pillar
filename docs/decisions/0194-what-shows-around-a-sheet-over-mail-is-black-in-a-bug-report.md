# 0194. What shows around a sheet over mail is black in a bug report's screenshot

- **Date:** 2027-01-01
- **Source:** Orca task PILLAR-403, from the cold reviews of pull request 299 (PILLAR-378). The choices are the task author's, not Kyle's. Corrects [0047](0047-mail-views-are-blacked-out-in-bug-report-screenshots.md)'s assumption that a page sheet on an iPhone covers the mail below it, and replaces its account of the mark. Keeps [0041](0041-bugger-screenshots-go-to-orca.md) and [0167](0167-bug-report-redaction-is-a-seam-in-pillarui-that-the-iphone-app-must-install.md).

**Context.** 0047 takes the black off the mail while a sheet is over it, since Bugger paints a marked view without checking what covers it, and the sheet itself would be black. A sheet doesn't cover all of the mail. On an iPhone 18 Pro it starts 62 points down. On an open iPhone Duo it is 653 of 951 points wide, and senders and subjects can be read beside it. On both, the mail shows past the sheet's rounded corners.

**Choice.** `onSheetCovering` (`ios/Pillar/Reporting/CoveringSheet.swift`) also paints what shows around its sheet.

- While the sheet is still, everything in the window outside it is black, in steps along its corners and a point into its rim. Not only the mail: a bar's glass spreads a blur of the mail past the mail's own place, and the app's bars behind a sheet tell a report nothing.
- While the sheet slides in or out, or a finger drags anything in it, the whole window is black. The screenshot can hold a frame a little older than the sheet's place, so there is no moment at which both are known. Where black can't be exact, it is too much and not too little.
- While anything but another such sheet is over the sheet, the whole window is black too: a dialog, an alert, a menu, the text edit menu (Cut, Copy, Paste) over a selected word, a popover, a date picker, the photo picker, the file importer, a sheet without `onSheetCovering`. On an iPhone Duo their glass spreads the colour of the mail beside the sheet into what shows, and the photo picker has iOS resize the sheet under it in one step that nothing announces. It lasts until the thing's view has left the window, since a closed menu still shows for a while after UIKit says that nothing is presented. One rule covers every kind, so a new one needs no measuring.
- `mailIsCovered` and the marks on the mail work as before.

**Every mark is a stand-in.** 0047 says a mark is a clear `buggerRedacted()` view. Since pull request 299 no mark is: both the marks on the mail (`MailRedaction.swift`) and the black around a sheet are views of ours, in no window, that answer Bugger's questions themselves. They depend on what Bugger 2.1.0's `BuggerScreenCapture.redactedRects(in:)` reads: `window`, `isHidden`, `alpha`, `superview` and `convert(_:to:)`. Read that function again at every Bugger update. `MailScreenshotTests` fails if the black goes.

**What it costs.** A report taken during an animation can lose the app's own bars, or the whole screen, on purpose: a moving view's black covers its whole way, and a moving sheet's the window. A report taken with a dialog, a menu or a picker over a sheet is all black, on an iPhone 18 Pro as well, where none of them took on the mail's colour: such a report is not rare, since selecting text in compose does it, and it still has its text, and a leak is public. The reader sees black where the app was fine.

**A new sheet over mail** uses `onSheetCovering` only if nothing shows through it. A sheet with a small detent is see-through glass on iOS 26 and later, and would show mail inside its own frame: leave `onSheetCovering` off it, and the mail's marks stay on.

**Not chosen.** Cutting the sheet out of each mail view's own mark: it needs up to a hundred rectangles for each row of a list, and leaves the blur in the bars. Keeping what is over a sheet when its frame is well inside the sheet: glass takes its colour from some way off, so how far is enough would have to be measured for each kind, device and iOS release.

**Reopen if.** Bugger can leave a covered view's hidden part unpainted itself, or a sheet over mail is see-through and has to show in a report.
