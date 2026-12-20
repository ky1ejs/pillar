# 0064. Mail stored before the charset fixes is fetched again by a full sync and a pass after launch, which migration v8 owes

- **Date:** 2026-12-20
- **Source:** PILLAR-151 (goal PILLAR-117, M4), from PILLAR-126's review (PR #118); extends [0060](0060-odd-mail-fits-the-screen-and-decodes-by-its-bytes.md)

**Context.** Decision 0060 changes how a text part's charset is read, but a body is decoded once, when it is fetched, and the store keeps only the decoded text of a text part. Mail stored before the change keeps its old decoding ("RÃ©sumÃ©", control characters for curly quotes) until it is fetched again. The store has no raw bytes to decode again.

**Choice.**

- Migration v8 does what v3 did for the part fields (0053): it deletes the history id and any unfinished full sync's progress, so the next sync is a full one from the start. That sync stores every inbox thread whole again, its text decoded with the current rules.
- v8 first records a finished sync in `finishedSync` if the store held a history id (0055), so a synced, empty inbox doesn't read as a first sync. A store with no history id never finished a sync and gets no record.
- Mail out of the inbox is fetched again by a second, bounded pass, in the style of 0059's fill. v8 also writes `textRedecode`, one row holding a cursor, if the store holds mail. After launch the app runs `SyncEngine.redecodeStoredText` on a background task. It takes the stored messages out of the inbox that hold a text part, 50 at a time, lowest rowid first, fetches each with `messages.get`, decodes it with the current rules, and in one transaction stores its parts, reindexes its search row and moves the cursor. A message Gmail answers 404 for is left as it is. It clears the row when none is left. A pass cut short, or failed on the network, carries on from its cursor at the next launch.
- Nothing is deleted: the mail stays on screen until the sync replaces it, and attachments and inline images in the cache are untouched, since the cache is keyed by message and part, not by the rows the sync replaces.
- It runs once per store, as a migration, and the work is the sync's own: off the main thread, in pages that each commit with their progress, so an interrupted run continues from its next page, or starts again if Gmail has dropped the history.

**Reason.** It reuses a path that already exists and is already tested for interruption, and the inbox needs no new code. Re-decoding from stored bytes would need raw bytes the store doesn't keep, and keeping them for every text part to cover a one-time fix is the larger change. The pass for mail out of the inbox is the one extra fetcher, because the full sync lists only the inbox.

**Not chosen.** A marker and a fill after launch for the inbox too: it is the same full sync with more code. Only mail out of the inbox gets one, because the full sync doesn't reach it. Clearing stored text parts: a thread with no text would show an empty body until the sync, and the sync's invariant (a body for every shown message) would be broken in between.

**Reopen if.** A later change to the decoding rules needs the same again often enough to keep a decoder version in the store, or the full sync is too heavy for the mail a user holds.
