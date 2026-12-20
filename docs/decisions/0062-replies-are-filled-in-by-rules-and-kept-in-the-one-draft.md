# 0062. A reply or forward is filled in by `ReplyRules` and kept in compose's one draft, with its thread

- **Date:** 2026-12-20
- **Source:** PILLAR-131 (goal PILLAR-117, M4), FR-22 and FR-24; builds on 0057

**Context.** Each message in a thread offers Reply, Reply All and Forward (FR-24). Each opens the compose sheet filled in: a From (FR-22: the address the mail was sent to), recipients, subject, the threading headers and a quote. Compose keeps one local draft, which survives the app being killed, and with no connection Send refuses and keeps it (0057). A reply refused offline must still land in its thread when it is sent later, after a relaunch too.

**Choice.**

- `ReplyRules` (`ios/Pillar/Compose/ReplyRules.swift`), a plain type with unit tests, works out the draft from the original message and the account's sendable addresses. Its rules:
  - From: the first of the account's addresses in the original's `To`, then its `Cc`, ignoring case; for a mail the account sent, the address it went from; else the default address. A reply opened before the first send-as listing applies the same rule once the listing lands.
  - To: the original's `Reply-To`, else its `From`; for a mail the account sent, that mail's `To`. Reply All adds the original's other `To` and `Cc` addresses as Cc, none of the account's own and none twice.
  - Subject: `Re: ` or `Fwd: ` added once, never on top of one already there in any case (`Fw:` counts for a forward).
  - Threading: `In-Reply-To` is the original's `Message-ID`, `References` the original's `References` then that id, and the send goes into the original's Gmail thread. Ids that aren't one `<id>` are left out, so a malformed header can't stop the send. A forward has none of the three and starts a thread of its own.
  - Body: plain text, empty at the top where the cursor starts, then "On <date>, <name> wrote:" and the original's text with each line prefixed `> `. A forward holds the original's From, Date, Subject, To and Cc above its text, unprefixed. The quoted text is the original's plain part, or its HTML turned to text when it has none.
- The draft (`Draft`) carries what it is (`kind`) and the reply's `threading` (thread id, `In-Reply-To`, `References`). Both are optional, so a draft file written before this reads as a new mail. A refused reply is kept with them, and its later send goes into the thread.
- A reply is the one draft, as a new mail is. Opening one while a draft is kept asks first, as New Mail does: carry on with the kept draft, or discard it and open the reply. A reply closed as it opened, with nothing changed, isn't kept and isn't asked about.

**Reason.** Rules in a plain type are tested one by one, with no view, store or network, and the views only ask for a draft. Keeping the threading in the draft file, rather than looking the original up again at send time, means a kept reply sends into its thread even when the original has left the store, and the file stays the one place a draft lives (0057). One draft rather than one per thread keeps 0057's single file and its rules for unconfirmed sends unchanged.

**Reopen if.** Kyle wants several drafts at once (a reply and a new mail side by side), a quick reply field under the thread, or replies written in rich text; or M3's outbox takes sends (then the threading moves with the draft into the queued send).
