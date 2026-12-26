# 0096 — Inbox swipe re-arming and scroll

Date: 2026-12-26

On iPhone, Kyle found that dragging back and forth within one Inbox swipe gave feedback only the first time. He asked for the impact to repeat when the swipe re-arms and for vertical scrolling to stop once horizontal intent is confirmed. This updates the feedback from [0095](0095-inbox-swipes-arm-at-one-third.md).

Each transition into the armed state gives one light UIKit impact. The swipe can disarm and re-arm several times before the finger lifts. The one-third threshold, horizontal dominance requirement, and release position still determine commitment.

Once a row drag is classified as horizontal and swipe actions are available, pause the list's touch pan until the drag ends or is cancelled. Programmatic layout and scroll adjustments can continue. A vertical-first or ambiguous drag leaves the list pan available, as does selection mode.

Revisit the feedback and scroll feel after trying both directions on iPhone.
