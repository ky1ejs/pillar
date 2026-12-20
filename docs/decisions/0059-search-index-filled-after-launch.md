# 0059. Mail stored before the search index is indexed after launch, not by migration v6

- **Date:** 2026-12-20
- **Source:** PILLAR-149 (goal PILLAR-117, M4), from PILLAR-135's review (PR #112); supersedes decision 0056's rule that migration v6 fills the index for mail already stored

**Context.** Decision 0056 has migration v6 create the FTS5 table `messageSearch` and fill it for the mail already stored. The migration runs on the thread that opens the store at launch. Turning a few thousand HTML bodies to text there (4.5 ms for an 80 KB newsletter on the mac studio, more on a phone) could outlast iOS's launch watchdog, and the rolled-back migration would start over at every launch. v6 has shipped and can't be edited.

**Choice.**

- v6 leaves the table empty. It still calls `SearchIndex.indexAll`, which now only empties the new table.
- Migration v7 adds `searchIndexFill`, one row while the fill is owed, written only when the store holds mail. It reads no message's parts.
- The app starts `MailStore.fillSearchIndex` on a background task once the store is open. It works in batches of 100 messages, lowest rowid first. Each batch's rows are worked out in a read transaction and written in a write transaction of their own, which skips a message that has a row by then or whose rowid no longer holds it. It clears the marker, in a write transaction, once no message lacks a row. Its transactions run through GRDB's async `read` and `write`, so the task holds no cooperative thread while a batch runs.
- A fill cut short keeps its batches and the next launch carries on. Search answers from what is indexed so far meanwhile.
- A store that ran v6 when v6 still filled the index gets the marker too if it holds mail, and the fill's one pass finds nothing to write.
- Opening a v5 store of 5,000 newsletter-style HTML mails of about 10 KB each takes about 9 ms on the mac studio's simulator; the test holds it to 500 ms.
- Everything else in 0056 stands: the table, its columns, the tokenizer, `apply` keeping the index in step, the query and the scopes.

**Reason.** Filling after launch keeps the migration to schema work and one row, whatever the store holds. The marker makes the check at every later launch one read. Working rows out in a read transaction keeps a batch's HTML parsing from holding up sync's writes. Changing what `indexAll` does, rather than v6, leaves every store with the same schema whichever v6 it ran.

**Alternative.** Cache each part's text when it is written, so the fill parses no HTML. That needs a new column, filled for stored mail all the same, so it doesn't remove the fill.

**Reopen if.** The fill after launch is too slow for a store much larger than a phone's mail, or a release needs the index whole before search opens (a progress state on the search screen, or cached part text so the fill parses no HTML). A later migration that changes the indexed columns must index with code of its own, since the fill and `apply` use the live `SearchIndex` code.
