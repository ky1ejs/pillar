# 0098. A thread's avatar sender is worked out when its row is read, not stored, and the avatar adds no height to the row

- **Date:** 2026-12-25; the row layout on 2026-12-26
- **Source:** PILLAR-238 (goal: Sender avatars, PILLAR-237). Which message the avatar stands for, the 40 pt circle (smaller in some rows, see "Row layout") and the initials come from the goal's setup, which Kyle confirmed in PILLAR-D95. The row layout follows Kyle's answer to PILLAR-D99.

**Context.** An inbox row and a search result show one avatar for a thread. It stands for the sender of the newest message the thread shows that the account didn't send, or of the newest it shows when the account sent them all. Whether the account sent a message is judged as in decision 0093: it has the `SENT` label, or it is from the primary address or an accepted alias, compared without case. So the answer depends on the thread's messages, their labels and the send-as list. The `thread` table keeps the other summary fields as columns, which `ThreadSummary.refresh` recomputes in each write that changes a thread's messages or labels.

**Choice.** No column and no migration. `InboxThread.columnsSQL`, which the inbox, the offline search and `MailStore.threadRows` share, reads the avatar sender's address and name with one subquery per row. The subquery takes the thread's shown messages by the index on `message(threadId)` and picks one with a single `max` over a key: mail from others first, then the newest date, then the highest id. SQLite defines the other columns of such a query as those of the row the `max` came from. A thread the store doesn't hold gets the same rule in `InboxThread.init?(id:messages:ownAddresses:)`.

**Row layout.** The first layout narrowed the snippet, so some rows grew by 20 pt. Kyle answered on 2026-12-26: "I don’t see why you need to change rows height or remove lines. Just put the icon on the right." So the avatar is on the right, no row is taller than without it, and the snippet keeps its two lines. The rest is the agent loop's reading of that answer, not Kyle's words:

- The avatar sits beside the sender and subject lines only, with the date to its left. The snippet runs under it at the row's full width, so it wraps where it did before.
- Below the default text size, the circle shrinks to the height of those two lines where they are under 40 pt. From the default size up it is 40 pt.
- The message count and the date each stay on one line, scaled down where they don't fit. Beside the avatar, a large date would wrap more often and add height.

`InboxRowAvatarTests` holds the heights.

**Reason.**

- It can't fall behind. A stored column would also have to be recomputed for every thread an address sent to whenever the send-as list changes, which today writes no thread. The inbox's observation reads the send-as table, so a new listing refreshes the rows by itself.
- It needs no fill at launch for mail already stored.
- It is cheap enough. On `InboxPerformanceTests`' store (5,000 inbox threads of 50,000), the fastest cold inbox read took 44.7 ms with it and 35.2 ms without, against a limit of 200 ms. The first 50 search results took 10.1 ms or less with it, against a limit of 50 ms, no slower than without. Both were on the mac studio's simulator, in a Debug build.

`theInboxQueryReadsTheIndexWithoutAScanOrSort` holds the plan: the subquery uses the index on `message(threadId)`, and nothing sorts. The send-as table, a handful of rows, is read whole.

**Alternative.** Two columns on `thread`, kept by `ThreadSummary.refresh` and filled by a migration. The inbox would read them for nothing, but the send-as listing would have to find and refresh threads, and the fill would run over all stored mail.

**Limits.** SQLite's `lower` folds ASCII letters only (decision 0093), and the row made in Swift folds every letter, so the two can differ for an own address with other letters in another case. Search results already on screen keep the avatar they were read with until the next search, as their other fields do.

**Reopen if.** (proposed) The inbox read gets close to its limit on a large mailbox, or a query has to filter or sort by the avatar sender.
