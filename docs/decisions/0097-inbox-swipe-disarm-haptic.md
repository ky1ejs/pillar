# 0097 — Inbox swipe disarm haptic

Date: 2026-12-26

After trying [0096](0096-inbox-swipe-rearming-and-scroll.md) on iPhone, Kyle asked for an undo bump as the swipe checkmark turns off (PILLAR-247).

During a horizontal drag, give one soft UIKit impact as the swipe disarms and one light impact as it arms. The different impacts tell the user which way the checkmark changed. Samples that hold the same state are silent. Release, reset and interruption are silent too. Release still uses its final position to decide whether to commit Archive or Trash.

Revisit the softness if the two impacts are hard to tell apart on iPhone.
