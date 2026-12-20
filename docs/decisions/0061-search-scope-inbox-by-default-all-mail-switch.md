# 0061. Search looks through the inbox by default; one All Mail switch, off at every session, widens it to all stored mail

- **Date:** 2026-12-20
- **Source:** PILLAR-136 (goal PILLAR-117, M4); the design Kyle confirmed in PILLAR-D43; the store half is decisions 0056 and 0059

**Context.** FR-28 to FR-30 ask for search that finds inbox mail without archived mail in the way, finds everything with a switch, and works offline. Decision 0056 built the store's full-text search with two scopes; this record settles what the inbox's search screen does with them. Asking Gmail for mail the phone doesn't hold is the next task (PILLAR-137).

**Choice.**

- The search field sits above the inbox. While its text has a letter or digit in it, the results stand in for the inbox, as inbox rows, newest first; with none, the inbox shows.
- **Inbox** is the default scope: threads the inbox shows (`SearchScope.inbox`). An archived thread that matches isn't listed.
- **All Mail**, one switch above the results, widens the search to every stored thread except those whose every message is in Trash or Spam (`SearchScope.everythingStored`). A message in Trash or Spam, or a draft, never brings its thread in. "Stored" means what sync left on the phone: inbox threads whole, and threads that left the inbox as they were then (`SyncEngine`'s invariant).
- The switch is off at the start of every search session, never remembered. A session ends with Cancel, when the field loses focus with nothing in it, when the text is cleared while the field has no focus (the clear button after opening a result or scrolling), at sign-out, and at a UI test's scenario switch. Opening a result and coming back keeps the session, its text, switch and results.
- Offline search matches plain words: every word must match as the start of a word, ignoring case and accents, and nothing typed is read as a search operator (decision 0056). It reads only the store, so it works with no connection.
- Each change of the text or the switch starts a new search, off the main thread. Only the newest search's answer is shown; an earlier one that finishes later is dropped. The results of the last finished search stay up while the next runs.
- The search text is mail-adjacent: the field is blacked out in bug report screenshots like the mail views (decisions 0041, 0047), the placeholders never repeat it, and nothing logs it. A failed search logs the error's type only.

**Reason.** Inbox by default is what Kyle asked for: archived mail stays out of the way until he asks for it. Not remembering the switch keeps every search starting from the same place, so a search never silently includes archived mail because of an earlier one. Dropping stale answers by a counter, rather than waiting for each search, keeps typing responsive while the newest text always wins. The field is a SwiftUI text field above the list rather than `.searchable`, whose search bar is UIKit's and can't carry `redactedMail()`.

**Reopen if.** PILLAR-137 asks Gmail with All Mail on: its results join after the stored ones, and the switch's meaning grows to "and Gmail, with a connection". Also reopen if Kyle wants the switch remembered, search operators offline, or suggestions, recent searches or filters (out of scope here).
