# 0058. The attachment cache is capped at 256 MiB, evicting the least recently opened files and keeping inbox mail's inline images

- **Date:** 2026-12-20
- **Source:** PILLAR-150, handed on from PILLAR-125; follows [0053](0053-attachment-bytes-cached-on-disk.md)

**Context.** Decision 0053 left the attachment cache with no size cap: it holds every attachment opened and every inline image fetched for mail the store still holds, and drops a file only with its message or on sign-out. A few large attachments opened from an inbox kept whole can fill hundreds of MB of the phone. 0053's "Reopen if" names this case.

**Choice.**

- The folder's total size, the bytes of its part files (a `<part>.named/` link shares its file's bytes and adds nothing), is capped at 256 MiB (`AttachmentCache.defaultLimit`). The app uses that limit; there is no setting for it.
- The cap is enforced after a fetch writes its file and at the end of `removeFilesOfDeletedMessages()`, which `MailModel` runs after each sync that succeeds. A folder at or under the cap is not touched, and nothing is read from the store then.
- Files go in order of when they were last opened, oldest first, until the folder fits. A file's modification date is its last-opened time: a fetch sets it by writing, and every later request for the part sets it to now. Each file goes with its `<part>.named/` folder, and a message folder left empty goes too. An evicted part is fetched again the next time it is opened.
- Never evicted: a part with a fetch under way (a request is waiting on it or the fetch is writing it, including the file a fetch has just written); a part a request is still using (pinned until the request has read or linked its file); the file handed out last, to Quick Look (it stays until another file is handed out, so the folder can sit one file over the cap; reading bytes for an inline image does not count as handing out); and an inline image of inbox mail, as `InlineImages.shownInline(in:)` (0053) names it for a message whose thread is in the inbox, which D46 B wants readable offline. A file in the message folders that the cache doesn't name, such as the temporary file an atomic write fills, is not counted or removed. Inline images of mail that has left the inbox are evicted like attachments.
- The folder can stay over the cap when the files that can't go are most of it. Sync fetches an inbox inline image only up to 5 MB (0053), so that remainder is bounded by the inbox, not by what the person opens. An inline image fetched at open that is larger counts in it.

**Reason.** Opened attachments are the part of the cache a person's own use grows without bound, and they can be fetched again, so they are what yields. Last-opened order keeps what is in use. Inbox inline images are what makes inbox mail read whole offline, so they stay. A cap checked after each write and each sync keeps the overshoot to one file. The limit is a constant because the task leaves a settings screen out of scope; 256 MiB is large enough for a large mailbox's attachments in ordinary use and small on a phone's storage.

**Not chosen.** Evicting by age alone, which drops files a person is still using; evicting inline images of inbox mail too when over the cap, which breaks offline reading; keeping a separate index of last-opened times in the store, when the file's own date does the work with nothing to keep in step with the disk.

**Reopen if.** The cap is too small for how the app is used, or the files that are kept alone grow past it, or Kyle wants the limit set from Settings.
