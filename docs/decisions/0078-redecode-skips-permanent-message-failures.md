# 0078. Redecode skips permanent per-message fetch failures

- **Date:** 2026-12-24
- **Source:** PILLAR-183, the PR 123 sweep finding; supersedes 0064's handling of per-message fetch failures

**Context.** A permanently refused or malformed message fails its entire redecode batch. Since the queue starts in message-id order each time, every later message can wait forever.

**Choice.** The redecode pass leaves a message's stored body unchanged and removes its owed entry when Gmail returns 404, an invalid response, or a 400 for the individual message request. A 403 can represent an account or project refusal, including daily quota, missing scope or a disabled API. Every 403 leaves the batch owed, including unclassified refusals. Network errors, exhausted rate-limit and server retries, and sign-in errors also leave the batch owed. Successes and permanent skips commit in the same transaction, after the cancellation check; cancelled work removes nothing.

**Reason.** One bad message must not prevent the rest of this one-time migration. Keeping the old body preserves offline reading. The existing client owns retries and their backoff.

**Reopen if.** Another decoding migration needs a user-visible list of messages it could not refresh.
