# 0164. Opening a thread marks it read

- **Date:** 2026-12-28
- **Source:** Kyle, 28 December 2026: "Emails are not marked as read" in Pillar. Extends 0083 to the read state.

**Context.** The inbox showed Gmail's unread state, but nothing in the app changed it: a thread read in Pillar stayed bold there and unread in every other client.

**Choice.**

- **An open marks the thread's shown messages read.** The thread view shows every message in full, so all of its unread messages count as seen, scrolled to or not. A message that arrives while the thread is up is marked too.
- **Only while the app is in use.** A push can sync mail into a thread left on screen. As with 0099's opened domains, that mail isn't seen until the app is active again. While the account is still being restored, the mark waits for it.
- **Once per message per open.** If another client makes a message unread again while the thread is open here, it stays unread until the thread is next opened.
- **The existing queue carries it.** The mark removes `UNREAD` from the exact messages on screen, in the outbox of 0082 and 0083, so it works offline and a reply the user hasn't seen stays unread. It follows that queue's rules for Gmail's errors, including its order: a mark Gmail refused for good is parked, shows the inbox's "Retry Mailbox Edits", and holds later edits of that thread until then.
- **A failure to queue it shows no alert.** The user didn't ask for the mark, and the thread stays unread, which is true.

**Reason.** It is what Gmail's own clients do on an open, and the queue already gives the offline, ordering and reply safety an unread mark needs.

**Reopen if.** (proposed) Pillar gets a "Mark as Unread" action, which must keep the open thread from marking itself read again, or the thread view starts to collapse messages.
