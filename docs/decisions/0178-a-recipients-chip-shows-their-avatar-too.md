# 0178. A recipient's chip shows their avatar too

- **Date:** 2026-12-30
- **Source:** PILLAR-289 (goal: sender avatars), from Kyle on 2026-12-27: "the contact images or logos of recipients are not showing in the compose view". How the chip draws it is the agent loop's choice. Extends [0136](0136-a-recipients-avatar-shows-the-icon-the-phone-holds.md), whose rule and reasons hold here unchanged, and changes how a chip of [0104](0104-recipient-fields-are-chips-over-the-kept-text.md) looks.

**Context.** Since 0136, the suggestions under To, Cc and Bcc show each person's avatar. Once one is picked, the chip is what compose shows of them, and it had only the name or address. The Focus mockup draws chips that way; Kyle's words are why the app differs from it.

**Choice.**

- A chip that holds an address shows the recipient's avatar at its leading edge, before the name or address, by 0136's rule: the contact's photo, or else the company picture the phone already holds for the address's domain (its published logo, or else its website's icon, 0135), or else initials. Chips start no request and record nothing, as the rest of compose.
- The avatar is as tall as one line of the chip's text, at every text size, and level with the first line where the label wraps. So a chip of one line is no taller than before.
- A chip that isn't an address shows none, since there is nobody to show. A selected chip keeps its avatar. A chip being edited is the entry's text, with none.
- VoiceOver reads a chip as before: the avatar is hidden from it, since the chip's label and value name the person.

**Reason.** The avatar tells two chips with alike names apart at a glance, and shows that the person picked is the one meant. Going by the line's height keeps the field as compact as 0104 made it.

**Alternative.** The avatar at the suggestions' 40 points: easier to see, but each line of chips would be nearly twice as tall, with the message pushed down under the keyboard.

**Limits.** The picture goes by the address, so it doesn't wait for the chip's name, but the initials do: a chip whose name is still being looked up shows one letter from its address, then the name's initials. A chip is wider by the avatar, so fewer fit on a line, and a long address is cut, or at accessibility sizes wraps, sooner. To's summary line, shown while To isn't edited, is text alone.

**Reopen if.** (proposed) Kyle wants the avatar in To's summary line too.
