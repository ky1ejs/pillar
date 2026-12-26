# 0104. Recipient fields are chips over the kept text

- **Date:** 2026-12-26
- **Source:** PILLAR-208 (goal: Focus Composer & Recipient Autocomplete). Reads 0090 (the Focus layout), 0102 (the suggestions and their lookup).

**Context.** To, Cc and Bcc were one text field each, read back by splitting on commas, semicolons and white space. The goal asks for one removable chip per recipient, with the person's name where the app knows it, invalid text kept for correction, and Send off until it is resolved. The kept draft (`Draft`, `DraftStore`) already holds each field as text, a draft from before this change must still open, and the send must carry exactly what the field shows.

**Choice.**

- Each field is a `RecipientList` in `ComposeModel`: its chips, in order, and the entry being typed, which sits after the last chip or at a chip's place while it is edited. The draft keeps the field as text, every entry joined with a comma and a space (`RecipientList.text`), so the draft's format is unchanged. A draft opens with every entry a chip, invalid ones too, whether written before chips or after. The send reads the chips and the entry, in order.
- A chip is made when a suggestion is picked; when a comma, semicolon, space or line break follows typed text; and when the field loses the cursor, which Return and Next do. Text that isn't one plain address is kept as a chip in the error style, with its text as typed, and keeps Send off and its field expanded.
- A chip shows the name the app knows for its address, else the address. Names come from the suggestion picked, and for any other chip from the same local lookup the suggestions use (`MailStore.recipientSuggestions`, decision 0102), asked once per address for an exact address match. They are held in the model only, never in the draft, and the To summary reads the same names. A chip whose name another chip in the sheet with another address shares shows its address instead, and VoiceOver reads every chip's address as its value.
- A tap selects a chip and a second tap turns it back into the entry's text at its place. Backspace in the empty entry selects the chip before the entry, and a second removes it; VoiceOver has a Remove action on each chip. The entry is a SwiftUI text field with a vertical axis, a `UITextView`, and `RecipientKeys` hears the Backspace as a change of nothing in an empty text view, alongside its Return and paste handling (PILLAR-204).
- The chips wrap onto as many lines as they need (`RecipientFlow`); no chip is wider than the field. A chip is one line, a long one truncated in the middle, except at accessibility sizes, where its label wraps onto as many lines as it needs so the whole address shows. Each is mail in a bug report's screenshot (`redactedMail()`).

**Reason.** Keeping the draft as text means nothing that reads or writes drafts changes, and a draft from any version opens the same. A model of chips over that text, rather than chips read back from the text on each change, is what lets a chip keep its place while edited, be selected and removed, and carry a name the text doesn't hold. Names from the local lookup need no new storage: the recipient index already has the newest name for every address.

**Alternative.** Keep the draft as a list of recipients with names: richer, but a new draft format with a migration of kept drafts, for names the index already gives. A `UITextField` subclass of our own for the entry, which would hear Backspace through `deleteBackward`: it would leave SwiftUI's focus, which Next and the sheet's layout use (PILLAR-204), for a bridge of its own.

**Limits.** A name looked up arrives a moment after the chip, which shows its address until then. Names aren't kept with the draft, so a reopened draft shows names only once the lookup answers, and an address no stored mail names shows as itself. Duplicates across fields and pasted lists with names are PILLAR-209's.

**Reopen if.** The draft needs to keep names, or iOS stops asking a text view's delegate about a Backspace in an empty text view.
