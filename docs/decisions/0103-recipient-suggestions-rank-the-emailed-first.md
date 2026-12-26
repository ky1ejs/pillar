# 0103. Recipient suggestions rank the people the account emailed first, by how often and how lately

- **Date:** 2026-12-26
- **Source:** PILLAR-206 (goal: Focus Composer & Recipient Autocomplete). Supersedes the order in 0102 (newest mail first); reads the index of 0093.

**Context.** Compose's recipient lookup (decision 0102) matched people in the store's recipient index (decision 0093) and listed them newest mail first, so whoever wrote last came first, a newsletter above a friend Kyle writes to every week. The goal wants the people Kyle has emailed first, and the spec gives 100 ms from a keystroke to the suggestions on a large mailbox.

**Choice.**

- The lookup still reads only the recipient index, so it knows every address in stored mail, senders and every To, Cc and Reply-To, and its matching and its one row per address with the newest non-empty name stay as 0102 made them.
- An address is emailed when it is in the To or Cc of mail the account sent: a message with Gmail's `SENT` label, or one from a sendable address (the primary address or an accepted alias, as `MailStore.fetchSendableAddresses` reads them, compared without case). Being the sender or the Reply-To of sent mail is not being emailed. A message that names an address in both its To and its Cc is one send.
- The order: every emailed address before every address never emailed; among the emailed, more sent messages first, and for equal counts the newer last send; among the rest, the newer stored mail naming the address in any role; then the address, so the same store gives the same order on every call.
- One query works it out (`RecipientLookup.suggestions`): the matching addresses, then each one's index rows through the `(address, internalDate)` index, grouped by address into the count, the last send and the last mail, ranked and cut to the limit before the name of each kept row is read. Only a To or Cc row looks up its message's labels and sender; the send-as list is read once per lookup. As 0093 has it, sentness is read when the lookup runs, so a relabel or a new send-as listing moves an address with no write to the index, and a deleted message or an emptied store takes its addresses out of the next lookup by the index's cascade.
- The index's shape stays as 0093 made it: no new migration. `RecipientLookupPerformanceTests` measures the lookup on the 55,000 messages `InboxPerformanceTests` builds, with their people replaced by 6,000 made-up addresses (each fourth message sent by the account to three of them), fastest of 5 samples held to 50 ms: MEASURED.

**Reason.** Emailing someone is the strongest sign Kyle will write to them again, and is rarer than receiving mail, so it decides first; count before recency keeps a regular correspondent above someone written to once last week. Ranking from the per-message rows when the lookup runs keeps the index free of totals that every write, relabel and send-as change would have to recompute (0093's reason), and the measured times leave the view half of the 100 ms.

**Alternative.** A score mixing count and recency, as some mail clients use: it can put a frequent old correspondent above a recent one or the reverse, but it needs a decay constant nothing here could tune, and its order is harder to predict and to test. Stored per-address totals, as 0093's "Reopen if" allows: quicker reads, at the cost of keeping them on every write; not needed at these times.

**Limits.** Mail sent from an alias that was later removed from the send-as list, with no `SENT` label, no longer counts. Every lookup ranks all the matching addresses, so a one-letter text on a much larger store costs more than the fixture's; the timing test is where to see it.

**Reopen if.** A lookup on a real store misses the 50 ms (then store per-address totals beside the rows), or the order should weigh recency against frequency.
