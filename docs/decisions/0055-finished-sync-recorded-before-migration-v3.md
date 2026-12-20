# 0055. A finished sync is recorded before migration v3 drops the history id

- **Date:** 2026-12-20
- **Source:** PILLAR-143 (goal PILLAR-117, M4), from the cold review of PILLAR-123's PR 102

**Context.** Migration v3 deletes the history id so the next sync is a full one that fills the new part fields (0053). The app read "a sync has finished" as "the store has a history id", so a user whose inbox was empty and synced saw the first-sync screen again, and offline an error, until that full sync ended. A shipped migration is never edited, and a later migration runs after v3 has already dropped the id.

**Choice.** `Schema.migrate` migrates a store that has not run v3 to v2 first. If it holds a history id, it records that in a new table, `finishedSync`, in its own transaction, and then runs the rest. Migration v5 creates the table, empty, for every other store. `MailStore.hasSynced()` is true when the store holds a history id or a `finishedSync` row, and `MailModel` reads it. Sign-out empties the table with the rest. The sync engine reads neither: with no history id it still runs a full sync from the start.

**Reason.** Nothing else survives v3 and a schema-free fix has nowhere to keep the fact. Recording it before v3 runs is the only point at which the id still exists, and a stop between the two steps leaves the record and v3 still to run. Keeping the history id instead would have made the engine run an incremental sync and skip the part fields.

**Reopen if.** A later migration needs to drop sync state again (record it the same way), or the app needs to tell a store that finished a sync before v3 from one that finished after.
