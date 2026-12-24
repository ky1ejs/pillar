# 0076. CID image candidates use rendered references and image evidence

- **Date:** 2026-12-24
- **Source:** PILLAR-179, M4 sweep

**Context.** Some senders use a generic binary MIME type for a CID image. Mail can also name a CID in a responsive image's source set or in a lazy-load placeholder. The attachment list, sync, and the web view share a rule for inline parts under [0053](0053-attachment-bytes-cached-on-disk.md) and [0071](0071-sync-fetches-inbox-inline-images-ahead.md).

**Choice.** The CID handler can serve candidates from image source sets with valid descriptors when WebKit selects and requests them. A part named only by a responsive candidate remains listed as an attachment and is excluded from sync prefetch and offline retention. Opening the message can load that candidate through the attachment cache, which fetches bytes Gmail stores separately if they are missing. Ignore `data-src` and `data-srcset`. A part declared `application/octet-stream` is eligible when its filename extension identifies a known image MIME type. The CID handler checks the bytes against that image type before it serves a generic part. For direct CID references, the attachment list keeps a generic part’s row unless the message itself includes bytes that pass the same check, so separately stored or rejected parts remain available to open. A specific non-image MIME type stays an attachment even when the filename looks like an image.

When the message includes both an unnamed calendar part and a named calendar attachment, omit the unnamed copy if their in-message bytes match. The named part qualifies through a calendar MIME type or the combination of generic binary MIME type and an `.ics` extension. Both stay available when their bytes differ or the named attachment's bytes can only be fetched on a tap. A standalone calendar remains available.

**Reason.** This keeps real CID images visible and preserves the tap-to-fetch rule for attachments whose identity can't be verified from the message.

**Reopen if.** Gmail supplies an identity hint for separately stored calendar copies, or supported inline image formats require a different byte check.
