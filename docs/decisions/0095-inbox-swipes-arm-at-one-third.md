# 0095 — Inbox swipes arm at one third

Date: 2026-12-25

In PILLAR-D93, Kyle said that inbox swipes took too much travel on iPhone and asked for haptic feedback. This updates the threshold in [0089](0089-inbox-swipe-commit-follows-release-distance.md).

Archive and Trash arm at one third of the touched row's width when horizontal travel is more than twice vertical travel. The first arming in each gesture gives one light UIKit impact along with the visual readiness indicator. Moving back below the threshold clears visual readiness. The gesture can arm again silently, and finger-up commits only if the release position qualifies.

Revisit the travel and feedback after trying both directions on iPhone through TestFlight.
