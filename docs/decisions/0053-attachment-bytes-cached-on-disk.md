# 0053. Attachment and inline image bytes are cached on disk by message and part, and dropped with their message

- **Date:** 2026-12-19
- **Source:** PILLAR-123 (goal PILLAR-117, M4); Kyle's answer B to PILLAR-D46

**Context.** Inline images, attachments and forwarding (FR-24, FR-27) need a part's bytes. The store keeps bodies as decoded text per part and attachments as metadata only. Gmail sends a large part behind an attachment id, fetched with `messages.attachments.get`, and a small one inside the message (`body.data`), with no id to fetch it by later. Kyle chose, in PILLAR-D46 (B), to fetch inline images of inbox mail at sync and attachments on a tap; that fetching is PILLAR-124, 125 and 140. This record is about where the bytes live once fetched.

**Choice.**

- `AttachmentCaching` (PillarSync) serves a part's bytes as a file. The live cache writes each part to `Application Support/Pillar/Attachments/<message id>/<part id>`, both percent-encoded to one path component (the empty part id Gmail gives a single-part message's only part becomes `%`, which no encoded id can be), with the store's file protection (readable after the first unlock) and left out of backups. A second request is answered from disk; requests for one part at the same time share one fetch.
- Bytes Gmail sends inside the message are kept in the store at sync (`messagePart.inlineData`), so the cache serves them without a call. Text body parts stay text.
- The store also keeps each part's Content-ID and whether it is inline (migration v3). Mail stored before v3 gets them through a full sync: the migration drops the history id and any unfinished full sync, and the next sync stores every inbox thread whole again.
- A message's files go when the store no longer holds the message: `removeFilesOfDeletedMessages()` removes them. The tasks that first create the cache in the app (PILLAR-124, 125) run it after each sync. On sign-out they call `removeAllFiles()` right after the store is erased (PILLAR-147): it cancels every fetch under way, marks them so none writes its file, and empties the folder. `removeFilesOfDeletedMessages()` is not enough there, because it keeps the folder of a message with a fetch in flight, and that fetch would write after the cleanup returns, leaving the previous account's bytes on a phone that no longer syncs. A fetch checks, just before it writes and with no suspension between check and write, that no `removeAllFiles()` ran since it began. A request that was waiting on a cancelled fetch throws `CancellationError`. There is no size cap.

**Reason.** Application Support, not Caches, because the point of D46 B is that inbox mail reads whole offline, and iOS may empty Caches when space runs low. Keying by message and part id matches how the store names a part, and Gmail messages don't change, so a stored file never goes stale. Deleting with the message keeps the cache no bigger than the mail the store holds, which is the inbox kept whole plus what was opened. Re-running the full sync reuses the path that already keeps the inbox whole, rather than a second backfill path with its own tests.

**Reopen if.** The folder grows large enough to matter on the phone (then add a size cap or drop files of mail out of the inbox), Kyle wants attachments kept across a sign-out, or a later part needs bytes before the message is stored.
