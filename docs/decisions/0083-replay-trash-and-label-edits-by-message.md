# 0083. Replay trash and label edits by message

- **Date:** 2026-12-24
- **Source:** PILLAR-163 under M3 (FR-35 and FR-36)

**Context.** Gmail can receive a reply while a phone still has an older view of the conversation. An offline trash action must leave that reply available. Label edits can also reverse each other before delivery, or after a request reached Gmail without a response.

**Choice.** Save the message targets and the desired label membership in the archive outbox in the same transaction that updates the local conversation. Apply pending and delivered edits in queue order when Gmail data reaches the store. A fresh thread read after delivery clears the overlay.

Claim the targets durably before sending a request. An inverse cancels only the overlapping targets of an edit that has never been claimed. Keep a later inverse in the queue once dispatch may have begun, so it can correct an earlier request with a lost response. Batch adjacent compatible label edits.

Save the newest visible message's Gmail internal date when queuing Trash. Read the current thread before replay. If it contains a visible message outside the targets with a later date, remove the Inbox label only from the original targets still present. Otherwise call Gmail's Trash operation on each original visible message. An older queued edit with no snapshot date, or an extra visible message with no usable date, takes the conservative archive path. The targets never expand during replay.

**Reason.** Exact targets protect replies even when they arrive during the requests. The durable claim distinguishes edits that can cancel locally from edits Gmail may already have accepted, and the overlay keeps stale reads from undoing either intent.

**Reopen if.** Gmail adds conditional per-message mutations that can enforce the reply check when it accepts the request, or Pillar changes the order in which it dispatches edits of the same thread.
