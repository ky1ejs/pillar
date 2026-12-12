# 0021. The loop's working defaults

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, "Defaults the loop uses"; `.loop/settings.md`

**Context.** The founding doc set defaults the loop uses unless the owner says otherwise.

**Choice.**

- Agent guidance is an agent-agnostic `AGENTS.md` at the repo root.
- The cold reviewer posts from the same GitHub account as the author.
- When main breaks, the loop asks before reverting.
- Limits: 3 tasks at once, 3 failures and 3 full reviews per task, 200 turns.
- Screenshots go on a `loop-media` branch and show fixture mail only.
- Tests never touch the real mailbox; they use fakes.
- Dependabot's pull requests aren't auto-approved. The owner starts a cold review on each, then approves and merges it.

**Reason.** Tests use fakes as homelab's `gmail-mcp` does. Screenshots show fixtures because the repo is public (0003). Dependabot isn't an admin, so the Auto-approve workflow doesn't approve its pull requests (0018). For the rest, reason not recorded.

**Reopen if.** The owner changes a default. Record the change as a new record.
