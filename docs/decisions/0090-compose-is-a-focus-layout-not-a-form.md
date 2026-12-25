# 0090 — The compose sheet is its own scrolling layout, not a Form

Date: 2026-12-25

The Focus composer goal (PILLAR-200) gives the compose sheet the layout of its primary mockup's "02 Write" state: under the pinned bar (PILLAR-201), one To row, one subject row, then the message, which takes the rest of the sheet. PILLAR-202 makes that layout.

The sheet is one `ScrollView` holding a column of plain rows with separators between them, not a grouped `Form`. A `Form` gives each section insets and a card background, and sizes the message as one row among the others, so it can't run full height or read as the page the mockup draws. The column scrolls as one: the To and subject rows scroll away with the message, and the bar above it never moves.

To and the subject together are at most 88 points tall at the default text size with the keyboard up, so on the smallest iPhone the message keeps most of the space above the keyboard. Their padding is a scaled metric, so the rows grow with the text size and never clip it. `ComposeTests.testFocusToAndSubjectFitIn88PointsWithTheKeyboardUp` holds the bound.

Cc and Bcc show on demand, from a "Cc/Bcc" control at the To row's trailing edge. The rows hide again once both are empty and neither has the cursor. A draft, reply or forward with Cc or Bcc filled opens with them closed, and the control says which hold addresses and how many ("Cc 2", "Cc 1, Bcc 1"). A field with an entry that isn't an address always shows, so its "Not an address" line is never hidden. Whether the rows are open isn't kept in the draft. `ComposeModel` holds that state and decides which rows show; the view only reports where the cursor is.

Revisit this if a `Form` or `List` gains a full-height text row without section insets, or if the To summary (PILLAR-203) or the keyboard toolbar (PILLAR-210) needs more than 88 points above the message.
