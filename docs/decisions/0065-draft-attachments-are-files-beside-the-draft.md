# 0065. A draft's attachments are files beside it; a forward fetches the original's at Send

- **Date:** 2026-12-20
- **Source:** PILLAR-132 (attachments in compose and on a forward, the attachment part of FR-24), under goal PILLAR-117 (M4); builds on decisions 0053, 0057 and 0062 and Kyle's answers to PILLAR-D45 (A) and PILLAR-D46 (B)

**Context.** Compose keeps one local draft as a JSON file that survives the app being killed (0057). Attachments add bytes that can run to megabytes, from the photo picker, the file importer, or the original of a forward. Attachment bytes are fetched on a tap, never at sync (PILLAR-D46, B), so a forward's attachments are usually not on the phone when it opens. A send needs a connection (PILLAR-D45, A), and Gmail refuses a message over its size limit.

**Choice.**

- An attached file's bytes are copied at once into a file beside the draft, one per attachment, under a folder per draft: `Application Support/Pillar/Draft-attachments/<draft id>/<attachment id>`, readable after the first unlock like the draft. `Draft.json` lists each attachment's name, type, size and where its bytes are. The files go with the draft: a send that went, Discard and sign-out remove them, and keeping another draft removes every other draft's folder. A compose sheet only ever removes its own draft's folder (0062).
- A forward starts with every attachment of the original that its body doesn't show inline (the ones the thread's attachment list shows), as references to the stored message's parts, with no bytes fetched. Send fetches each through the attachment cache (0053), its row showing it downloading, and copies the bytes beside the draft, so a later retry doesn't fetch it again and the cache's cap (0058) can't take it away. If one can't be fetched, Send says so and sends nothing; the draft isn't marked unconfirmed, since nothing went. Kyle can remove that row to send without it.
- Gmail's limit is 25 MiB (26,214,400 bytes) of the raw message as built, attachments counted as their base64 (`OutgoingMail.maxMessageBytes`; Gmail's help on attachments gives 25 MB as the most a sent mail carries). Before anything is fetched, compose refuses a mail whose attachments' base64 and text alone pass it. The send service checks the built message exactly before `messages.send`.
- Photos come from the system photo picker, which runs outside the app and needs no photo library permission; files from the system file importer. Neither adds a permission string or an entitlement.

**Reason.** Copying a picked file at once is the only way to keep it: a file importer's URL is lent for the moment, and a photo picker item can't be read after a relaunch. Files rather than bytes in the JSON keep each keystroke's draft write small. Fetching a forward's attachments at Send rather than when the forward opens follows PILLAR-D46 B: nothing is fetched until Kyle acts, and a forward he cancels costs nothing. Copying them out of the cache once fetched makes the draft whole on its own, as a draft refused offline must be. Checking the limit before fetching avoids downloading 25 MB that can't be sent.

**Reopen if.** M3's outbox lands (a queued send then needs its attachments kept until it goes, not only while the draft is open), Gmail's limit changes, or resumable uploads become in scope.
