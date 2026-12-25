# 0102. Recipient suggestions come from the local recipient index, newest mail first

- **Date:** 2026-12-25
- **Source:** PILLAR-205 (goal: Focus Composer & Recipient Autocomplete). PILLAR-206 replaces the order with its ranking; PILLAR-207 adds Contacts.

**Context.** Typing in To, Cc or Bcc lists the matching people under that field, as the goal's mockup draws its "Find a recipient" state. The people must come from somewhere the app has without asking anyone, typing must never wait on the lookup, and it must work with no connection. PILLAR-235 (decision 0093) had already merged an index of every address in stored mail when this started.

**Choice.**

- Suggestions come from the store's recipient index (`recipientAddress` and `recipientName`, decision 0093) and nothing else: no Gmail call, no service call, no Contacts. `MailStore.recipientSuggestions(matching:limit:)` (`RecipientLookup`) reads it on the store's reader, off the main thread.
- A person matches when the typed text, trimmed and ignoring case, is a prefix of the address, of the domain after its `@`, or of a word of a name stored mail gave the address. Text of several words matches a name with a word starting with each; text with an `@` is matched against addresses only, so "may@" is May's address, not every May. The address and domain matches are ranges over the index's `(address, internalDate)` and `(domain)` indexes, and the name match is an FTS5 prefix query with each typed word quoted, so nothing typed is read as FTS5 syntax.
- Each address is one result, with the newest non-empty name stored mail gave it; two people with one name and two addresses are two results. Results come newest first, by the newest stored message naming the address in any role, at most 8 of them in compose.
- The lookup reads the current entry: the text after the field's last separator (comma, semicolon or white space), as `ComposeModel.entries` splits a field. A lookup runs for each change of that entry while the field has the cursor; each one is counted, and a result shows only while its count is the latest, so an older keystroke's answer never replaces a newer one's.
- The list shows under the field's row, in place of the rows below it (Cc, Bcc, the subject, attachments and the message), and the field's "Not an address" line waits while it shows. A tap replaces the entry with the address and a comma and space, and the cursor stays in the field. Each row is mail in a bug report's screenshot (`redactedMail()`), and one VoiceOver button that reads the name, then the address.

**Reason.** The index already holds every address in stored mail, kept by every write, and answers prefix matches from its indexes, so reading it costs no migration and gives the same people the ranking task will rank; the task's first plan, a scan of stored messages' senders, would have been replaced by PILLAR-206 anyway. Reading only the local store keeps the lookup working offline and keeps typed text off the network: what Kyle types in To is never sent anywhere until the mail is.

**Alternative.** Read the stored messages' senders, as the task first planned: no dependence on the index's fill, but a scan of every message per keystroke on a large store, and only senders. Ask Gmail or the service: more people, but nothing offline, and every keystroke sent over the network.

**Limits.** Until the index's fill of mail stored before it finishes (decision 0093), the lookup answers from what is filled so far, so an older correspondent can be missing for a few seconds after the first launch with the index. A name match finds any name the address was ever given, not only the newest it shows. Addresses show as the index keeps them, in lower case. The account's own addresses are suggested like anyone else's. A name typed with a space can't be looked up whole, since a space ends the entry.

**Reopen if.** PILLAR-206's ranking replaces the order (it records its own rule), suggestions should come from anywhere but the phone, or a name with spaces needs to be typed whole.
