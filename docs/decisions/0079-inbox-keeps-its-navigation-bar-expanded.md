# 0079. The inbox keeps its navigation bar expanded

- **Date:** 2026-12-24
- **Source:** PILLAR-185 and PILLAR-D74. Extends 0074.

**Context.** A scroll can minimize the system navigation bar. When a thread opens, iOS can expand that bar while the inbox is still visible and compensate for the new inset by changing the list's content offset.

**Choice.** Keep the inbox navigation bar expanded while scrolling. Continue to use the system's automatic search placement.

**Reason.** The inbox and thread transition can use a consistent viewport without intercepting native scrolling or having to restore a saved offset.

**Reopen if.** The system can minimize the inbox bar while leaving its content in place through a push and pop.
