# 0064. Mail stored before the charset fixes is fetched again by one full sync, which migration v8 owes

- **Date:** 2026-12-20
- **Source:** PILLAR-151 (goal PILLAR-117, M4), from PILLAR-126's review (PR #118); extends [0060](0060-odd-mail-fits-the-screen-and-decodes-by-its-bytes.md)

**Context.** Decision 0060 changes how a text part's charset is read, but a body is decoded once, when it is fetched, and the store keeps only the decoded text of a text part. Mail stored before the change keeps its old decoding ("RÃ©sumÃ©", control characters for curly quotes) until it is fetched again. The store has no raw bytes to decode again.

**Choice.**

- Migration v8 does what v3 did for the part fields (0053): it deletes the history id and any unfinished full sync's progress, so the next sync is a full one from the start. That sync stores every inbox thread whole again, its text decoded with the current rules.
- v8 first records a finished sync in `finishedSync` if the store held a history id (0055), so a synced, empty inbox doesn't read as a first sync. A store with no history id never finished a sync and gets no record.
- Nothing is deleted: the mail stays on screen until the sync replaces it, and attachments and inline images in the cache are untouched, since the cache is keyed by message and part, not by the rows the sync replaces.
- It runs once per store, as a migration, and the work is the sync's own: off the main thread, in pages that each commit with their progress, so an interrupted run continues from its next page, or starts again if Gmail has dropped the history.

**Reason.** It reuses a path that already exists and is already tested for interruption, and it adds no column, no marker and no second fetcher. Re-decoding from stored bytes would need raw bytes the store doesn't keep, and keeping them for every text part to cover a one-time fix is the larger change.

**Not chosen.** A marker and a fill after launch, as in 0059, that clears text parts and fetches them: it is the same full sync with more code. Clearing stored text parts: a thread with no text would show an empty body until the sync, and the sync's invariant (a body for every shown message) would be broken in between.

**Limit.** Only inbox threads are fetched again. A stored thread out of the inbox keeps its old text until it returns to the inbox, when it is fetched whole.

**Reopen if.** A later change to the decoding rules needs the same again often enough to keep a decoder version in the store, or the full sync is too heavy for the mail a user holds.
