# 0089 — Inbox swipe commit follows release distance

Date: 2026-12-25

PILLAR-214 follows iPhone feedback on [0085](0085-inbox-swipes-keep-the-touched-thread.md). The fixed 76-point swipe committed during short gestures, and the row disappeared as soon as the store changed.

Archive and Trash arm at 40% of the touched row's width when horizontal travel is more than twice the vertical travel. The visual feedback follows the current finger position. Releasing below that distance cancels, even after crossing the line. Velocity does not enter the decision.

At commit, the existing queue path starts at finger-up. The departing row slides off in the swipe direction. Removing its stable ID from the List animates the following rows into place. A held touch keeps its original thread and receives any earlier swipe removal in its snapshot. Reduce Motion skips the dismissal animation. Trash still keeps new replies outside the original message targets.

Revisit the fraction and dismissal timing after iPhone feedback on deliberate first-attempt swipes.
