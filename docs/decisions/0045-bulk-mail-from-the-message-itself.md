# 0045. The notification rules tell bulk mail from the message itself, not from the Digest label

- **Date:** 2026-12-13
- **Source:** PILLAR-27; Orca decision PILLAR-D6 (2026-12-12), Kyle: "I think we should have separate and stronger heuristics in Pillar's backend to know when to send a notification. This is common functionality in many apps that doesn't need AI."; docs/service.md, "Notification rules"
- **Supersedes:** 0009, as the main way digest mail stays silent. Its rule stays as an extra signal.

**Context.** Decision 0009 kept digest mail silent by ignoring mail carrying the Digest label. The homelab labeller adds that label on a timer, while the service polls every 30 seconds, so new mail rarely has the label when the rules see it. Digest mail then went on to the later rules, and could alert through `wrote_to` or the sign-in and booking exceptions.

**Choice.** The service decides whether a message is bulk mail from the message itself, with the metadata the change feed already reads: Gmail's category labels (Promotions, Social, Forums, Updates), a `List-Id` or `List-Unsubscribe` header, `Precedence: bulk`, `list` or `junk`, `Auto-Submitted` with any value but `no`, and a no-reply sender. Each signal is its own rule with its own reason code, after the exceptions. The rules before them combine with them like this:

- Mute, the Digest label and own mail still come first.
- A VIP beats every bulk signal.
- A reply in a thread the account wrote in beats every bulk signal, `Auto-Submitted` too, as it did before, so a mailing list reply and a ticket system's reply alert, and so does an out-of-office reply.
- A sender the account has written to counts only for mail that carries no bulk signal of its own (a list header, bulk `Precedence`, `Auto-Submitted` or a no-reply sender), so that sender's newsletter stays silent. A bulk category alone doesn't stop it, so FR-3 keeps its meaning: a known sender's mail that Gmail files in a category still alerts.
- Sign-in codes and bookings beat every bulk signal, as they beat the bulk categories before.

The Digest label stays as rule 2: silent when it is already there, and no rule waits for it. The metadata read asks for the headers the rules read and no others (`From`, `Subject` and the four bulk headers); it no longer asks for `To`, `Cc` and `Date`, which nothing read. `TestBulkCorpus` is the specification of the signals, in the way decision 0039 makes the subject corpus the specification of the exceptions.

**Reason.** Kyle chose heuristics in the service over waiting for the labeller (PILLAR-D6). The headers are the ones mail software sets for lists and automated mail (RFC 2369, RFC 2919, RFC 3834), cost no extra request, and need no model or new network call. Holding `wrote_to` to mail with no bulk signal of its own follows the task's acceptance criteria: a newsletter from a sender Kyle once wrote to must stay silent, and a newsletter carries list headers. The criteria also say the existing exceptions keep their meaning, so the thread reply rule and a known sender's mail in a category behave as before; narrowing either is Kyle's call.

**Alternative.** Wait for the labeller and read the labels again before alerting (delays every alert); read the labels again only before a push (helps only if the labeller has run); accept the race (digest mail outside Promotions alerts). PILLAR-27's earlier options list them; Kyle's answer replaced them.

**Reopen if.** (proposed) Mail from people the owner writes to is kept silent because it carries a list header, often enough to matter; or out-of-office and other automated replies in threads the owner wrote in alert often enough to matter.
