# 0001. Build the full client, with no sidecar stage

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, "Approach" and D1

**Context.** The decision record behind the project leaned toward a small sidecar app first, fixing notifications and snooze for Apple Mail in about 6 to 9 days.

**Choice.** Build the full iOS client in one go, with the homelab mail service as its notification and snooze backend. FR-14, D2 and D13, which only the sidecar needed, were dropped.

**Reason.** The owner: "I don't want to go with a sidecar first." The full client fixes all six wants, including swipes, wrong mail on tap, slow bulk triage, alias pickup, search scope, speed and offline.

**Reopen if.** A finished Gmail-native client ships. The owner: "A finished Gmail-native client would beat any first version of mine." (FOUNDING.md, "Outside check").
