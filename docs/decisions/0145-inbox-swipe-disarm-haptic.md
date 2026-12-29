# 0145 — Inbox swipe disarm haptic

Date: 2026-12-26

Written as 0097, a number [0097](0097-bug-reports-take-photos-and-dictation.md) already held; renumbered 0145 (PILLAR-335), since open pull requests held 0140 to 0144.

After trying [0096](0096-inbox-swipe-rearming-and-scroll.md) on iPhone, Kyle asked for an undo bump as the swipe checkmark turns off (PILLAR-247).

During a horizontal drag, give one soft UIKit impact as the swipe disarms and one light impact as it arms. The different impacts tell the user which way the checkmark changed. Samples that hold the same state are silent. Release still uses its final position to decide whether to commit Archive or Trash, and gives the usual light impact if that is the first qualifying sample since the swipe was unarmed. A cancelled release, reset or interruption discards the drag state silently.

Revisit the softness if the two impacts are hard to tell apart on iPhone.
