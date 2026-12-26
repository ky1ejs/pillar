# 0088. Queue unsent mail and reconcile uncertain delivery

- **Date** 2026-12-25
- **Source** PILLAR-169, M3 (FR-35 to FR-37)
- **Extends** [0081](0081-store-an-immutable-outgoing-message-before-dispatch.md)

**Context.** An outgoing snapshot already contains the complete MIME message. A connection failure can happen before Gmail receives the request or after Gmail accepts the message. Gmail’s Sent search can lag delivery.

**Choice.** Send live when possible. A pre-dispatch connection failure moves the snapshot to the queue and Compose confirms that handoff. The independently stored MIME includes reply headers, attachments and the original Gmail thread ID. A forward stays in a new thread. Reconnect, launch, foreground and refresh request a serial outgoing replay that runs independently of incoming Gmail sync. A replay requested while another is settling its claims runs once those claims are settled. The mail service has no role in these sends.

Before replay can submit queued mail, it searches Gmail’s Sent folder for the stored Message-ID and claims the queued snapshot in a database transaction. Once claimed, that snapshot is uncertain until the client records acceptance or receives a definitive refusal. A crash, failed lookup or search miss leaves uncertain mail eligible for receipt lookup only. A legacy unresolved or refused snapshot follows the same rule because earlier builds could record an ambiguous send as refused after a search miss. A definitive connection failure or cancellation before handing the POST to the transport may requeue the snapshot. After a live attempt commits that handoff, it asks sync for a replay pass so a concurrent reconnect cannot miss the queue. A Gmail rate-limit refusal leaves the snapshot queued with a durable retry deadline. The next POST requires a fresh Sent lookup. A permanent refusal during replay keeps the snapshot available locally and surfaces a status in the inbox. A positive receipt settles the send and releases its MIME bytes.

**Reason.** The local transaction controls which worker can submit the immutable message. Gmail does not treat a caller-supplied Message-ID as a deduplication guarantee, so an uncertain send can be confirmed safely only by a receipt.

**Reopen if.** Gmail provides a send endpoint with an idempotency guarantee or a definitive way to check delivery after a lost response.
