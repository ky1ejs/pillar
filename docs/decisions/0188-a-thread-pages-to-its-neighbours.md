# 0188. A thread pages to its neighbours

- **Date:** 2026-12-31
- **Source:** Kyle's request after the build with 0187.

**Context.** Archive and Trash in a thread went back to the list. Reading the next mail took another tap.

**Choice.** A thread opened from the inbox or search is one page of a horizontal, paging scroll over that list. Archive and Trash move on to the thread below, and back to the list after the last one. A swipe moves either way. A thread opened from Snoozed has no neighbours. On the first page, a rightward swipe goes back to the list (PILLAR-D171). The system's back gesture doesn't start over the pager, so the pager takes the drag itself, and the screen leaves without following the finger.

A neighbour shows its subject only, until it has been the thread on screen. So a swipe that isn't finished marks nothing read and loads no remote image, which would tell the sender the mail was opened.

**Reason.** The list's order is the order the reader works through it.

**Reopen if.** The blank neighbour during a swipe is a nuisance, and a way is found to draw one without loading anything from outside.
