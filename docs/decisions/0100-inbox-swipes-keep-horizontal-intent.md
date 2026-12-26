# 0100 — Inbox swipes keep horizontal intent

Date: 2026-12-26

PILLAR-249 follows Kyle's report that after [0096](0096-inbox-swipe-rearming-and-scroll.md), a swipe had to be nearly horizontal to trigger. The two-to-one ratio could reject the first sample or disarm a confirmed swipe as the finger drifted.

Classify the drag after a 10-point movement. Lock when horizontal travel exceeds 1.125 times vertical travel. The ratio classifies the same angle consistently at different distances. A small ambiguous movement can settle. A clear vertical lead or a still-ambiguous movement at 18 points yields to the list. Once a swipe locks, it owns the drag until it ends or is cancelled. Arming, disarming, and release use horizontal travel alone, with the same one-third row width threshold and light and soft impacts from [0097](0097-inbox-swipe-disarm-haptic.md).

Revisit the classification after Kyle tries angled swipes and vertical scrolling on iPhone.
