# 0012. The change feed polls Gmail every 30 seconds

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, D9 and NFR-15; docs/service.md (`PILLAR_POLL_INTERVAL`)

**Context.** The service can poll `history.list` or take a Pub/Sub watch with a pull subscription.

**Choice.** Poll every 30 seconds (option A).

**Reason.** The design record: "Pub/Sub ... later if 30 seconds feels slow." Polling uses 4 quota units a minute of 6,000, so quota is no constraint.

**Reopen if.** 30 seconds feels slow (the design record, quoted above). (proposed) Or NFR-3's proposed 60-second target is missed.
