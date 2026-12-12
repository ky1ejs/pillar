# 0021. The loop's working defaults

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, "Defaults the loop uses unless Kyle says otherwise" and decision 5; `.loop/settings.md`

**Context.** The founding doc set defaults the loop uses unless the owner says otherwise.

**Choice.**

- Agent guidance is an `AGENTS.md` at the repo root, written as the first task, and kept agent-agnostic (decision 5).
- The cold reviewer posts from the same GitHub account as the author.
- When main breaks, the loop asks before reverting.
- Limits: 3 tasks at once, 3 failures and 3 full reviews per task, 200 turns.
- Screenshots go on a `loop-media` branch and show fixture mail only.
- Tests never touch the real mailbox. They use fakes, as `gmail-mcp`'s do.

**Proposed, not settled.** The founding doc marks one more default "(proposed)": Dependabot's pull requests aren't auto-approved, and the owner starts a cold review on each, then approves and merges it. No source records the owner confirming it.

**Reason.** Screenshots show fixture mail only "since the repo is public". Dependabot's pull requests aren't auto-approved "because Dependabot isn't an admin, and the loop can't push to their workflow changes". For the rest, reason not recorded.

**Reopen if.** (proposed) The owner changes a default. Record the change as a new record.
