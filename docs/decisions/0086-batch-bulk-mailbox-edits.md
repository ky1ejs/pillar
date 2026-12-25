# 0086. Batch bulk mailbox edits

- **Date:** 2026-12-24
- **Source:** PILLAR-165 under M3 (FR-19), clarified by PILLAR-D82 A

Archiving many conversations needs to leave the cached inbox immediately and propagate through Gmail without one write per conversation. Verification and reply safety still apply separately to each conversation.

The inbox selects conversations by thread ID. A bulk edit saves one durable action ID across the selected threads' individual outbox rows in the same transaction that updates the inbox. The delivery lane sends one Gmail `messages.batchModify` for a compatible label change of up to 1,000 message IDs. A successful bulk action within that limit uses a second batch only when reply protection splits Trash and Archive. Receipts and verification still belong to each thread.

For bulk Trash, fetch current metadata and apply TRASH while removing INBOX on the eligible original messages. Gmail lists TRASH as a manually applicable label. If a fresh reply makes Trash unsafe under decision 0083, archive that thread's original messages in a separate batch because the two requests apply different labels. Settle the receipts for each successful request before sending the next. Single-thread Trash still uses the dedicated Trash endpoint. [Gmail labels](https://developers.google.com/workspace/gmail/api/guides/labels) · [Batch modify](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages/batchModify)

Revisit this choice if Gmail offers a batch Trash endpoint with conditional changes based on the current thread.
