# 0074. Inbox search uses the system toolbar

- **Date:** 2026-12-24
- **Source:** PILLAR-174. Supersedes the field placement and query redaction in 0061 and follows 0047 for mail and covering sheets.

**Context.** The inbox used a custom field at the top of its list so Bugger could redact the text. SwiftUI on iOS 27 can place search in the system's Liquid Glass toolbar. The toolbar owns the search field and can move it as search and the keyboard appear.

**Choice.** Give SwiftUI one search field for the inbox and its results at automatic placement. Keep the All Mail switch above the results. Bind the native field and focus to the existing search model so clear and close use the same session rules as before.

For a Bugger capture while search is active, black out the inbox search surface, including the toolbar and any results. This also covers a query with zero matches. When a sheet covers the inbox, the existing sheet visibility rule applies. Outside search, Bugger marks the individual mail views as in 0047.

**Reason.** System placement lets the platform choose where to put the idle control and the active field. Marking the search surface protects the query across those placements without relying on the system field's view hierarchy or fixed screen coordinates. A report made from active search can include the written description and diagnostics even when its capture is broadly redacted.

**Reopen if.** (proposed) SwiftUI or Bugger exposes a search-field redaction hook that can preserve the surrounding controls in the capture.
