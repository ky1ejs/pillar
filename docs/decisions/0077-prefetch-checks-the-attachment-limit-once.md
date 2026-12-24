# 0077. The attachment cache checks its eviction limit once after an inline image fetch-ahead pass

- **Date:** 2026-12-24
- **Source:** PILLAR-180, following [0058](0058-attachment-cache-is-capped-at-256-mib.md) and [0071](0071-sync-fetches-inbox-inline-images-ahead.md), which extends [0053](0053-attachment-bytes-cached-on-disk.md).

**Context.** Fetch ahead can write many inbox inline images at once. Each write used to enumerate the files, and each check over the limit read the HTML of cached inbox messages again.

**Choice.** A fetch-ahead pass with successful fetches checks the current cache size and inbox membership once when the pass finishes. An on-demand write and the cleanup after sync still check the limit immediately. The shared 256 MiB threshold evicts both regular attachments and inline images outside the inbox by last-opened time. Inbox inline images stay available offline, including images larger than 5 MiB opened on demand. The 5 MiB threshold applies to fetch ahead per part. Files in use and the last file handed out also keep their existing protection.

**Reason.** Fetch-ahead writes chiefly add protected files. A single check avoids repeatedly walking the directory and scanning the same HTML, while attachments can still be evicted after the pass. Mail can move out of the inbox during a pass, so the check uses the store as it stands when the pass ends.

**Low storage.** When a cache write reports that the device is out of space, the cache applies the same eviction order and protections to make space for the pending bytes. It then retries those bytes once. This can reclaim eligible attachments even below 256 MiB and lets the image stay available offline if the retry succeeds.

**Reopen if.** Inbox inline images alone take more space than Kyle wants to reserve on the phone. A separate hard cap would require leaving some inbox images uncached or evicting them while their mail is still in the inbox. Those images would need to be fetched online again, even after a successful sync or a prior open. The same issue applies to an image over 5 MiB opened online if a new cap covers all inbox inline bytes.
