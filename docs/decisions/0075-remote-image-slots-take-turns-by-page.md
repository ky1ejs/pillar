# 0075: Remote image slots take turns by page

**Date.** 2026-12-24.

**Context.** PILLAR-178. The six app-wide fetch slots in [0069](0069-tracking-pixels-are-decided-from-webkits-dom-and-images-load-through-the-app.md) served requests in arrival order. A single page with a long queue could delay images on every other page until its own queue drained.

**Decision.** Give waiting pages a turn in rotation, serving the oldest queued request on a page each time. Any one page can use all six slots while it is alone. When a second page queues, it joins the rotation without interrupting active fetches. Cancelling a queued request removes it immediately. An active fetch keeps its slot until the cancelled task returns.

This supersedes 0069's waiting policy. The 30-second limit applies to the network fetch after it starts. Time in the queue is additional and can exceed 30 seconds.

**Reopen if.** A long queue still delays images on other visible pages in normal reading.
