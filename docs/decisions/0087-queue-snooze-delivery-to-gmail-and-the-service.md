# 0087 Queue snooze delivery to Gmail and the service

2026-12-25 · PILLAR-166 · FR-11 to FR-16 and FR-35

Snooze changes two systems. The app needs to remove the conversation from the inbox when offline, while the service needs the return time to restore it and notify the user.

Write the return time, optimistic Inbox label change and Gmail outbox edit together. Cancellation hides the schedule and restores the local Inbox in the same transaction. Replay adds the Gmail `Snoozed` label and removes `INBOX` in a thread modification. Cancellation reverses the change. The Gmail queue preserves order with the other mailbox edits.

After Gmail accepts the latest edit, the service worker delivers that intent through the existing PUT or DELETE. It can retry or wait without occupying Gmail's mutation lane. This ordering keeps a delayed Gmail snooze from hiding a thread after the service has already returned it. The service accepts past return times, so a schedule that first reaches it late still returns. After the scheduled time, the app checks the service's pending list and syncs Gmail when the entry clears, including when the return push was missed.

Reopen if the service can register an inactive return time and activate it after the corresponding Gmail change, or if service delivery needs a revision the API can compare across clients.
