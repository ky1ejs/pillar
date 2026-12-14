# 0047. Mail views are blacked out in bug report screenshots, except while a sheet fully covers them

- **Date:** 2026-12-14
- **Source:** PILLAR-21 (PR 71) built it, under decisions 0023 and 0041; its cold review (finding "repo rules") asked for the record, handed on as PILLAR-91. No answer from Kyle: this writes down a choice the task made, as merged in `763d93f`.

**Context.** A bug report carries a screenshot, and under 0041 it ends up in Orca's storage. The app shows mail, so a screenshot can show real mail. Bugger 2.0.0 lets a view be marked (`buggerRedacted()`), and paints every marked view that is in the window black in the screenshot. It does not check what covers a marked view. A page sheet leaves the inbox in the window under it, so marks left on would black out the sheet, and the report would show nothing of the screen the person was on.

**Choice.** Mail is marked by default, and the marks come off only while a sheet fully covers the mail.

- A view that shows mail uses `redactedMail()` (`ios/Pillar/Reporting/MailRedaction.swift`). It puts a clear `buggerRedacted()` view in the view's background, unless the environment value `mailIsCovered` is true. In the background, so toggling the mark keeps the content's identity. Today: the inbox rows (`InboxView`) and the thread's subject and messages (`ThreadView`).
- A sheet that covers mail sets `mailIsCovered` while it is up. `onSheetCovering` puts a view controller inside the sheet. It reports `true` from `viewDidAppear`, once the sheet has finished appearing, and `false` from `viewWillDisappear`, as soon as it starts to go, so the mail is marked again before any of it shows. `MainView` does this for Settings and feeds its state to `.environment(\.mailIsCovered, ...)` on the stack.
- Fallback: `MainView` also sets the flag to false when `showsSettings` becomes false, in case `viewWillDisappear` was not seen.
- A new view of mail uses `redactedMail()`. A new sheet over mail uses `onSheetCovering` and feeds `mailIsCovered` the same way. `AGENTS.md`, Rules, says so.

**Reason.** The default is the safe side: a view that misses the flag is blacked out, and a person's report loses only some of the screenshot. The flag turns marks off for a sheet only so a report taken from Settings shows Settings. Turning the marks off from the sheet's own appearance callbacks ties the flag to what UIKit shows, not to a binding that flips before or after the animation.

**What the limits are.**

- iPhone-only (`TARGETED_DEVICE_FAMILY: "1"`) and portrait-only (`UISupportedInterfaceOrientations` is portrait), where a page sheet covers the mail below it. On an iPad, in landscape, or with a sheet that leaves mail showing (a medium detent, a popover, a form sheet), the mail would show unmarked while the flag is on. Adding any of these needs a change to this approach first.
- Only Settings sets the flag. A sheet that does not use `onSheetCovering` is blacked out (over-redaction). A mail view without `redactedMail()` shows in every report (a leak). Nothing checks for the second; review does.
- A page sheet on iPhone leaves a thin strip of the screen behind it above the sheet. The tests do not look at that strip. This record assumes it holds no mail text, and that was not shown.
- What rests on UIKit and was not proven. `viewWillDisappear` is taken to fire when a drag to dismiss starts, not when it ends, so the marks come back while the sheet is still on screen. A reviewer noted this was not shown: the tests dismiss by setting the binding false, not by dragging. The same goes for a drag that is cancelled (it is taken to bring `viewDidAppear` back, and so the flag to true again), and for a sheet that another sheet or an alert covers. If it fires at the end, a report taken during the drag shows the mail unmarked.
- The flag is false between the start of a presentation and `viewDidAppear`, so the marks are on and Bugger paints over the sheet in that time. A report taken then is blacked out, not leaked.
- What the tests show (`ios/PillarTests/Reporting/MailScreenshotTests.swift`, fixture mail only, through `BuggerScreenCapture` in a window of the test host): the inbox rows are black, they are not black with `mailIsCovered` true and are black again once it is false, the rows are black again in a capture taken while a real sheet is still on screen after its binding went false, and the thread is black. The tests measure solid black runs in the capture, not text. They run on one simulator.
- The screenshot is of the app's own window. Bugger's capture of other windows, and what the system draws over the app (the keyboard, an alert, the share sheet), were not looked at.

**Alternatives.** Marking nothing and sending screenshots as they are: rejected, since they would show mail. Leaving marks on under a sheet: rejected, since Settings could never be seen in a report. Not chosen: dropping screenshots from reports (0041 keeps them).

**Reopen if.** (proposed) The app supports iPad or landscape, a sheet with a detent or a popover shows over mail, Bugger checks what covers a marked view, or a drag to dismiss is shown to fire `viewWillDisappear` at its end.
