# 0122 — Shorter Inbox swipes with a distance floor for fast motion

Date: 2026-12-26

In PILLAR-D98 B, Kyle asked to shorten Inbox swipes a little, especially at speed. PILLAR-254 updates the threshold in [0100](0100-inbox-swipes-keep-horizontal-intent.md).

Archive and Trash arm at 30% of the touched row's width. After the gesture locks horizontally, an outward sample traveling at least 280 points per second over at most 80 milliseconds makes the 26% threshold available. The finger can reach that floor during the sample or within 80 milliseconds of it, while still moving outward. A reversal before the floor clears that eligibility. This reduced distance remains available in that direction until the finger travels back below it. Holding at or above it keeps the checkmark through a pause and through release. From below it a new outward sample must earn the reduced distance again. The checkmark, light and soft impacts, and release all use this same state. Cancellation clears it silently.

The 26% floor protects against short flicks at any speed. The direction lock and list pan behavior from 0100 remain in force. Revisit the speed and distances after trying both actions through TestFlight on iPhone.
