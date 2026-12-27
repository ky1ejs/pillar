# 0136. A recipient's avatar shows the company icon the phone already holds, with no verdict, and compose starts no request

- **Date:** 2026-12-27
- **Source:** PILLAR-288 (goal: sender avatars), from Kyle on 2026-12-27: "the contact images or logos of recipients are not showing in the compose view". The rule and its reasons are the agent loop's. Extends [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md), and uses the photos of [0108](0108-contact-photos-are-optional-and-kept-in-memory-only.md).

**Context.** Compose's recipient suggestions drew initials of their own and never the avatar that stands beside mail. That avatar shows a domain's icon only beside a message that passed DMARC (0106). A recipient has no message, so no verdict.

**Choice.** A recipient's avatar shows the first of these that there is:

1. The photo of the iPhone contact with the address, when Contacts can already be read. The avatar never asks for Contacts. Compose's "Suggest from Contacts" row stays the only place in compose that does (0105).
2. The icon `DomainIcons.icon(for:)` gives for the address's domain. That is the one lookup every avatar uses, so a change to it changes both, and compose has no rule of its own. It gives none for a shared mailbox's domain.
3. Initials, drawn as a sender's are.

`AvatarView` takes `isRecipient` to say that the address is one the user may write to, not one a message claims to be from.

**0106 stays true for mail.** An avatar beside a message still shows the icon only if that message passed DMARC.

**Compose starts no request.** Opening it, typing in To, Cc or Bcc and showing suggestions record no opened domain, start no walk and ask no site or DNS server. Opening verified mail stays the only thing that does (0099).

**Reason.** The verdict stops a forged From address from borrowing a company's icon. Nobody claims a recipient's address: it is where the mail will go, and the icon is found by that address's own domain. A lookalike domain therefore doesn't get the company's icon. Asking for icons while the user types would tell sites who the user is about to write to, before any mail is sent.

**Alternatives.** Show the icon only for an address that wrote verified mail: it needs a query for each person, and leaves out a company the user writes to first. Ask for missing icons as the list shows: more icons, but a request for each person who matches a letter or two.

**Limits.** A recipient at a company whose verified mail was never opened shows initials. The circle grows with the text size, as the list's old one did, and icons and photos are kept at 120 pixels, so at the largest sizes they look softer.

**Reopen if.** (proposed) Kyle wants icons for people he has never opened mail from.
