# 0184. A kept draft's uncommitted entry reopens as the entry

- **Date:** 2026-12-30
- **Source:** PILLAR-350 (goal: Focus Composer & Recipient Autocomplete), a follow-up from PILLAR-260's review on #239.
- **Extends** [0123](0123-a-pasted-list-is-chips-and-no-address-is-in-the-mail-twice.md). Its rule stands: a draft opens as it is kept, duplicates and all, with no message.

**Context.** A draft kept with an address still being typed, such as `MAYA@example.com` in Cc with `maya@example.com` a chip in To, reopened with that entry as a chip. A chip made on open skips the duplicate check, so Send could send the address twice.

**Choice.**

- The draft keeps where each field's entry sits among that field's chips: `toEntryAt`, `ccEntryAt` and `bccEntryAt`, indexes into `toChips`, `ccChips` and `bccChips`, or nil when the field has no entry. The chip arrays still hold every entry, the one being typed included.
- On reopen, the entry at that index is the field's entry again, at its place, not a chip. It goes through the duplicate check when it is committed: by Return, by the cursor leaving that field, or by Send.
- Only the field the cursor leaves commits its entry. Opening the sheet, and the cursor's first placement in a reply's body or a forward's To, commit nothing.

**Reason.** An index, not the entry's text, says where among the chips the entry goes when a chip was being edited, and which of two equal entries it is. Leaving the chip arrays as they were means a reader that doesn't know the new keys still finds them matching the text and reads every entry as a chip, as before.

**Limits.** A draft kept before this change has no `*EntryAt` keys, so its uncommitted entry still reopens as a chip with no duplicate check, and a duplicate kept that way can still be sent. A reader that doesn't know the keys drops them when it saves the draft again.

**Reopen if.** The draft stops keeping its chips one by one, or a recipient field can hold more than one entry being typed.
