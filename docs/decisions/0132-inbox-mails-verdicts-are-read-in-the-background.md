# 0132. The verdicts of inbox mail stored before the app read them are read in the background after a sync

- **Date:** 2026-12-27
- **Source:** PILLAR-290 (goal: sender avatars), from Kyle's report that many companies' icons don't show. Supersedes two parts of [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md): the "Mail stored before this" point, and the last alternative, which ruled out asking for stored mail's headers after launch. The rest of 0099 stands.

**Context.** An inbox row shows a company's icon only beside a message with a DMARC pass (0106). Mail stored before the app read verdicts has none, and 0099 read them only for a thread as it opened. So after one mail from a company was opened and its icon fetched, every older mail from that company kept its initials until each was opened too. In the first days after the update that is nearly the whole inbox.

**Choice.**

- **What is asked.** After each sync that succeeds, `SyncEngine` starts `VerdictBackfill`. It asks Gmail for the `Authentication-Results` header of each message an inbox thread shows that has no verdict, newest first, with the request 0099 describes, and stores the verdict. Mail outside the inbox is still asked for when its thread opens.
- **How often.** Each message once. One with no such header is stored as `unknown`. The store's null verdict is the only list of what is owed, so nothing else has to be kept in step.
- **What it isn't.** An open. It asks no sender's domain for anything and records no domain as opened.
- **Pace.** At most 4 requests at a time, 50 messages at a time, with 20 seconds between fifties: at most 150 requests a minute in a run, not counting the client's retries. Each fifty is stored in one transaction, so the inbox is read again once, not 50 times.
- **Cut short.** Closing the app, losing the network or signing out ends a run. The run after the next sync asks for what is still owed. It loses at most the answers of the fifty under way. After sign-out nothing is stored. A sync that ends during a run has it run once more.
- **Failures.** A 404, a 400 or an unreadable answer concerns one message (as in [0078](0078-redecode-skips-permanent-message-failures.md)): it is skipped, and the next run asks again. Anything else ends the run, after the client's own retries for a rate limit or a server error: no network, a sign-in or access refusal, or a limit that lasts. The answers already in are stored.

**Reason.** 0099 didn't ask because it would ask Gmail about mail nobody opens. That costs only requests: Gmail already holds the mail, and learns nothing. Not asking left out the icon in the one place a person looks for it. Only the inbox is asked for, because it is the list on screen, and it bounds the work.

The pace comes from Gmail's quota, 6,000 units a minute for each user, of which this request costs 20 ([Google's quota page](https://developers.google.com/workspace/gmail/api/reference/quota), read 2026-12-27). Four requests at a time without a pause would spend a minute's quota in seconds, and syncs and opened threads would be refused with it. At 150 a minute it uses half. The first fifty, which cover what is on screen, are read at once. An inbox of 3,000 such messages takes about 20 minutes of the app being open, over as many launches as that takes.

**Alternatives.** Fetching each thread whole again would fill the verdicts too, at six times the quota for a thread of one message. Asking only for the message a row takes its avatar from would make fewer requests, but would have to be worked out again as threads change, and the thread view needs the others. A background task that iOS schedules would finish sooner on a phone that is rarely opened, and isn't worth its own setup and tests for work that happens once.

**Limits.** 0099's limits on Gmail's header still hold: no real message was read to check its form. If Gmail's id differs, this stores `unknown` for the whole inbox, and a later fix would have to clear those to ask again.

**Reopen if.** Google changes the quota or what the request costs, syncs meet rate limits while a backfill runs, or search results outside the inbox should show icons without being opened (proposed).
