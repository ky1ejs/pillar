# 0108. Avatars show the iPhone contact's photo once Contacts is allowed, read on the phone, kept in memory only, asked for from Settings

- **Date:** 2026-12-26
- **Source:** PILLAR-240 (goal: Sender avatars, PILLAR-237). Where the prompt is offered and the usage text are Kyle's answer to PILLAR-D97, option A. Extends 0105, and replaces its usage text.

**Context.** An avatar shows a sender's initials (decision 0098). The person's photo is often in the iPhone's Contacts, which decision 0105 put behind `ContactsProviding` for compose's suggestions. Contacts needs the system's permission, and the inbox is the first thing Kyle sees, so a prompt there would come before he asked for anything.

**Choice.**

- An avatar shows the photo of a contact who has the sender's address, compared without case, cropped to the initials' own circle, in inbox rows, search results and threads. A sender with no contact, or whose contact has no photo, shows initials. Where several contacts share the address, the first with a photo is used.
- Photos are optional. The inbox, search and a thread never ask for Contacts. Photos show whenever access is already allowed, fully or for a limited set, such as after compose's "Suggest from Contacts".
- While access was never asked, Settings has a row, "Show contact photos", and a tap on it shows the system prompt. Once allowed, the row goes. Once denied, it says that photos are off and that iOS Settings turns them on, and avatars show initials with no message anywhere else.
- Photos are read on the phone only. `LiveContacts` asks the contact store for the thumbnail and no other field of the contacts who have the address, off the main thread, one read at a time and the newest request first. A read that no avatar waits for any more, because its rows scrolled past, is cancelled before it starts, so a fast scroll leaves no queue behind. A row shows initials at once and changes to the photo when the read returns.
- What a read found, a photo or none, is kept in memory only, by address (`ContactPhotos`). It is dropped when iOS reports that Contacts changed (`CNContactStoreDidChange`), when access changes, at sign-out, and when the app ends. With limited access it is also dropped each time the app becomes active or compose closes, since Kyle may have changed which contacts Pillar sees; the avatars on screen are then looked up again. Nothing is written to the store, a file, a log or the network.
- The usage text, for both uses: "Pillar suggests people from your contacts when you address a mail, and shows their photos beside their mail. Contacts stay on this iPhone." No entitlement: iOS needs none for Contacts.

**Reason.** Asking only from a row Kyle taps keeps 0105's rule for the whole app. Keeping results in memory means a row that scrolls back shows its photo in its first frame, and a mailbox of senders who are no contacts isn't looked up again and again. Keeping them nowhere else means nothing from Contacts can leave the phone, and nothing has to be erased or kept out of bug reports.

**Alternative.** Ask the first time the inbox shows: photos soonest, but a prompt before Kyle asked for anything (PILLAR-D97, option B). Offer nothing in Settings: photos would show only after compose's prompt (option C). Read every contact's photo once, at launch: one read, but it holds photos of people who never write, and grows with the whole of Contacts.

**Limits.** iOS doesn't tell the app when access changes, nor when Kyle changes which contacts a limited access covers: access stays limited and no notification comes. So the app checks when it becomes active and when compose closes. Until then, and for the moment the new lookup takes, an avatar can show the photo of a contact just taken away. No test reads the simulator's Contacts, so none covers the live type. What it relies on, that the contact store matches a whole address in any case and reports a change, was checked once with a scratch app and made-up contacts on an iOS 27.1 simulator. The real prompt and real contacts' photos are checked only on Kyle's iPhone.

**Reopen if.** Kyle wants photos offered elsewhere, or wants a way to turn them off in Pillar while compose's suggestions stay on.
