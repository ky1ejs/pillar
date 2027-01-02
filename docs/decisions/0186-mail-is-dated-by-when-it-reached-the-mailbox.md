# 0186. Mail is dated by when it reached the mailbox

- **Date:** 2026-12-30
- **Source:** Kyle's report that a new mail didn't show at the top of the inbox

**Context.** A forwarded newsletter reached the mailbox about 15 hours after its `Date`. Gmail's `internalDate` was the `Date`, so Pillar, which orders by `internalDate`, filed the new mail that far down the inbox. Apple Mail showed it at the time it arrived.

**Choice.** A message's date in the store is the time on its topmost `Received` header when that is after `internalDate` by no more than 7 days, and `internalDate` otherwise. It orders the inbox, a thread and search results, is the date shown, and is what queued Trash compares to find a newer reply.

**Reason.** The topmost `Received` header is added by the last server that took the message, so a sender's own headers sit below it. The date never moves earlier, so mail with no `Received` header keeps Gmail's date. An import tool could add a hop years after the mail was first delivered, and the 7 days keep that mail where it was.

**Not chosen.** A second stored column beside `internalDate`: nothing needs Gmail's value once stored. A full sync to redate stored mail: it fetches the whole inbox again for the few delayed messages in it.

**Reopen if.** (proposed) Mail delayed more than 7 days matters, or an import within 7 days of delivery moves mail Kyle expects to stay.
