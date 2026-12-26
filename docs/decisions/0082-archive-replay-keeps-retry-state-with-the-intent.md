# 0082 Archive replay keeps retry state with the intent

2026-12-24 · PILLAR-162 · FR-35 to FR-38

Archive replay shares the inbox's SQLite database. Record the failure count and next attempt time on the account's queued archive. After Gmail's request-level retries, a transport failure, rate limit or server error adds a durable delay of five seconds, doubling to a maximum of five minutes. A foreground retry checks the same deadline as a replay after relaunch. While the process is alive, a wake at the earliest eligible deadline retries the queue. Gmail auth failure pauses mutation delivery until a sync can try the account again.

A permanent Gmail refusal parks the archive. The inbox offers **Retry Archives** for the signed-in account. A combined mutation response does not say which row failed, so a permanent refusal is retried per archive to identify the affected intent. A 404 is checked against the thread's current message IDs so a missing message does not discard the archive of its surviving targets. A retired intent and a Gmail-accepted intent both need a fresh thread read before their overlays can be removed. Their stored states distinguish a disappeared target from acknowledged delivery.

Pending and parked archives keep their optimistic overlay over history and full sync. Later actions on the same thread wait behind a blocked archive, and other threads can still sync or replay. Gmail replay makes no request to the mail service.
