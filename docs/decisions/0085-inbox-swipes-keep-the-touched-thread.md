# 0085 — Inbox swipes keep the touched thread

Date: 2026-12-24

FR-17 calls for archiving and deleting on the first swipe. FR-18 requires a tap to keep the thread it started on while sync moves the inbox. Founding D11 considers SwiftUI list swipe actions and UIKit table swipe actions.

The SwiftUI inbox already uses a UIKit row touch recognizer to capture the thread ID at touch-down and hold the displayed order. Use that same recognizer for horizontal swipes. It holds the snapshot through a horizontal drag, gives up on a vertical drag so the list can scroll, and commits the action for the captured ID at finger-up. A right swipe archives and a left swipe moves to Trash. Each row offers the same actions to assistive technology. Both actions use the local mailbox queue, which updates the store before delivery to Gmail.

Revisit this choice if the list's native swipe actions can preserve the touch-down identity through a live reorder and pass the repeated first-attempt checks on the simulator and a phone.
