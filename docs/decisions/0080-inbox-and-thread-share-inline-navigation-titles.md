# 0080. Inbox and thread share inline navigation titles

- **Date:** 2026-12-24
- **Source:** PILLAR-198. Extends 0079.

**Context.** With horizontal navigation bars on iOS 27.1, the inbox's automatic title starts large and collapses as the list scrolls. Opening an inline-titled thread re-expands the inbox title while the inbox is still visible. In a recording of 60 synthetic threads, the rows moved down 52 points during the push even though the original scroll position was restored after an interactive pop.

**Choice.** Use an inline title in the inbox, matching the thread. Keep the navigation bar's minimization disabled and retain the system's automatic search placement.

**Reason.** Matching title heights removes the large-title area that iOS otherwise adds during the transition. The inbox uses the compact title at rest.

**Reopen if.** iOS animates between large and inline titles without shifting the visible inbox during navigation.
