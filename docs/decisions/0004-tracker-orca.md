# 0004. Track work in Orca

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 2

**Context.** The first answer was GitHub Projects. Later the same day the owner switched.

**Choice.** Orca, with one Orca project and a `Goal:` task per goal, in a workspace for this app. The repo's GitHub Issues aren't used. The loop acts through the owner's own Orca account, not a separate loop account.

**Reason.** The owner: "we're switching over to use Orca." Orca's MCP servers can create workspaces, labels and tasks, so an agent can run the tracker. The owner chose their own account ("Use my account"). Decision 5's limits (0007), not Orca, stop the loop deleting the workspace or changing its members.

**Reopen if.** The loop needs its own account, as kstack's Orca guide suggests, or Orca can't carry the loop's state.
