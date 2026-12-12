# 0009. The notification rules ignore mail carrying the Digest label

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, D6; docs/service.md (`PILLAR_DIGEST_LABEL`)

**Context.** A homelab labeller already sorts digest mail on a timer. The service polls every 30 seconds, so it may see digest mail before the labeller does.

**Choice.** The service ignores mail carrying the Digest label (option A). The labeller is not folded into the service.

**Reason.** One shared rule set keeps the labeller and the notification filter from disagreeing.

**Reopen if.** (proposed) The labeller is retired or moved into the service.
