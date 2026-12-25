# 0094 Merge scheduler snoozes into the local list

2026-12-25 · PILLAR-167 · FR-15 and FR-16

The Snoozed list observes the account's durable schedules in return-time order. It shows offline edits immediately, including cancellation, and can list a schedule whose conversation has yet to reach this phone.

Refresh the scheduler's list on the same worker that sends snooze edits. A pending local schedule or cancellation takes precedence over a remote read. An acknowledged edit can be superseded by a later service snapshot, including while its local overlay awaits confirmation. Publish the final Gmail thread and remove the finished schedule in the same transaction, as in decision 0087.

After sync, fetch any scheduled conversations missing from the cache. The list indicates when a conversation is unavailable and enables schedule actions once there is mail to restore.

The picker stores a future instant at whole-second precision. The picker and list display it in the phone's current time zone, and the Tomorrow Morning shortcut uses the local calendar.

Reopen if the scheduler exposes revisions that let clients compare concurrent edits or if the app adds accounts with separate scheduler endpoints.
