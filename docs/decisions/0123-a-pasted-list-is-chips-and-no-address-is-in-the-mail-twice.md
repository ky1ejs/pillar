# 0123. A pasted list is chips, and no address is in the mail twice

- **Date:** 2026-12-26
- **Source:** PILLAR-209 (goal: Focus Composer & Recipient Autocomplete). Extends 0104 (recipient chips) and 0102 (suggestions).

**Context.** 0104 left two things for this task: a pasted list that carries names (`Name <address>`, `"Name" <address>`), and the same address in To, Cc and Bcc. Typing splits on commas, semicolons and white space, which cuts a quoted name such as `"Chen, Maya" <maya@example.com>` apart.

**Choice.**

- A change to a recipient entry of more than one character that holds a separator, which is a paste, goes to the field whole (`RecipientKeys.onPasted`), and `ComposeModel.pastedRecipients(_:)` reads it: entries are separated by commas, semicolons, white space and line breaks, except inside double quotes and angle brackets. Every entry becomes a chip, the last too. A `Name <address>` gives the chip its name, held in the model with the other names (0104), never in the draft. Text that isn't an address, and a `Name <text>` whose text isn't one, is kept as an invalid chip as pasted. A single typed separator works as before.
- An address already a chip in To, Cc or Bcc, ignoring case, is not added again, however it comes: typed, picked from suggestions, pasted or kept by Return or the cursor leaving. Text that isn't an address is never refused. The sheet says where the address is (`ComposeModel.notice`: "maya@example.com is already in To") under the field being edited, in the secondary style: it isn't an error and doesn't turn Send off. VoiceOver announces it. It goes with the next change to any recipient field.
- Suggestions leave out every address already a chip in any field.
- A draft opens as it is kept, duplicates and all, with no message: the rule acts only on what the person adds.

**Reason.** A paste is the one input that is a whole list, so it is the one place the last entry can be made a chip at once and a quoted name read safely; typing a name never reaches the parser, since the space after its first word is already a separator. Refusing at the place a chip is made covers every route with one check. Not touching a kept draft keeps replies to all, and drafts from before this change, as they were.

**Alternative.** Merging a duplicate into the field it is already in, or removing it from the other: surprising, as it moves what the person wrote. Showing the message as an error: it blocks nothing, and the address is there.

**Limits.** A name given with a pasted address isn't kept with the draft, so a reopened draft shows it only if the lookup knows it (0104). A name with an unquoted comma (`Chen, Maya <maya@example.com>`) reads as two entries. An entry still being typed when the draft was kept reopens as that field's entry, not a chip, so the duplicate check runs when it is committed (PILLAR-350).

**Reopen if.** Gmail or the send needs a name kept with each recipient.
