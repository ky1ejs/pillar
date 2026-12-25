# 0087 Queue snooze delivery to Gmail and the service

2026-12-25 · PILLAR-166 · FR-11 to FR-16 and FR-35

Snooze changes two systems. The app needs to remove the conversation from the inbox when offline, while the service needs the return time to restore it and notify the user.

Write the return time, optimistic Inbox and Snoozed label changes, and Gmail outbox edit together. Pending edits preserve both memberships over stale reads. The app uses a local Snoozed label ID until Gmail assigns one. Cancellation hides the schedule and reverses both local memberships in the same transaction. Replay adds the Gmail `Snoozed` label and removes `INBOX` in a thread modification. Cancellation reverses the change. The Gmail queue preserves order with the other mailbox edits.

After Gmail accepts the latest edit, the service worker delivers that intent through the existing PUT or DELETE. It can retry or wait without occupying Gmail's mutation lane. This ordering keeps a delayed Gmail snooze from hiding a thread after the service has already returned it. The service accepts past return times, so a schedule that first reaches it late still returns. After the scheduled time, the app checks the service's pending list. When the entry clears, the app durably records that a Gmail refresh is owed, including when the return push was missed. It retries the thread read with backoff and clears the recovery row in the same transaction that publishes the fresh Gmail thread.

A DELETE acknowledges the durable cancellation. An earlier scheduler operation can still be in flight to Gmail. The existing GET response reports pending cancellation IDs separately from schedules due to return. The app keeps its cancellation overlay through the scheduler's Gmail work and the fresh thread read, and publishes the settled snapshot and retires the overlay together. A service that predates the status field leaves the overlay in place and the app checks again on a later sync. The Snoozed label is read-only in manual label actions because its membership and the return schedule change together.

A PUT acknowledges the schedule before it reaches Gmail. A preceding return or cancellation can still reach Gmail first. The service reports whether it has applied each listed return time. The app preserves the schedule overlay until that exact time is confirmed applied and a fresh Gmail read commits. With an older service that omits application status, the overlay stays until the return is confirmed.

Later Gmail triage can proceed during scheduler retries. When the scheduler settles, the app retires the snooze overlay and requeues accepted Inbox and Trash edits that followed it in the same transaction. Replay uses the original message targets and queue order so a late scheduler write cannot undo those actions.

Reopen if the service can register an inactive return time and activate it after the corresponding Gmail change, or if service delivery needs a revision the API can compare across clients.
