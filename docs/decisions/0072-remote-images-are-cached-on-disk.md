# 0072. Remote images are cached on disk

- **Date:** 2026-12-23
- **Source:** PILLAR-155, PILLAR-D57 B; follows [0069](0069-tracking-pixels-are-decided-from-webkits-dom-and-images-load-through-the-app.md), superseding the offline and caching limits of [0063](0063-https-images-load-and-likely-tracking-pixels-stay-blocked.md) and 0069.

**Choice.** An approved image's scheme request reads the cache before taking a fetch slot. A miss forwards the approved response and its chunks to WebKit as they arrive. The fetcher requires HTTP 200 without a Content-Range header and checks the declared length when present. The handler stores the bytes and MIME type only after the bounded response completes successfully. The full https URL is hashed to its filename. The cache stores one atomic file per URL, charges the entire file against its cap and uses the modification date as the last opened date. Its actor finishes each read or write before eviction can run. Files go oldest first until the folder fits.

The cache lives in Application Support/Pillar/RemoteImages beside Attachments, with complete-until-first-user-authentication protection and excluded from backups. It has an independent 256 MiB limit, like the attachment cache (0058). This permits a large collection of mail images on a phone without allowing disk use to grow with every message opened. An entry larger than the cap is served without being stored.

Each page captures the cache's generation. Sign-out advances the generation and removes the folder, so even a late response from an earlier page cannot recreate files. Only the handler's approved https images are eligible, and the DOM and tracker rules still apply on every open.

**Freshness.** Cached images remain until evicted or signed out. Remote images in mail rarely change, and fetching a newer copy would tell its sender about a second open. Cached images open offline without an image fetch.

**Verification.** FR-25 tests cover a real web page re-opened with a failing fetcher, the image's measured box, an excluded pixel, disk persistence, least-recently-used eviction and sign-out through the mail model while a fetch is under way, and an offline miss which leaves no entry. A controlled transport checks delivery before the response ends, clean completion, and rejection of truncated or partial responses without a cache entry.
