# 0004. Track work in Orca

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 2

**Context.** The first answer was GitHub Projects. Later the same day the owner switched.

**Choice.** Orca, with one Orca project and a `Goal:` task per goal, in a workspace for this app. The repo's GitHub Issues aren't used. The loop acts through the owner's own Orca account, not a separate loop account.

**Reason.** The owner: "okay, we're switching over to use Orca." Orca PR 236 lets Orca's MCP servers create workspaces, manage members and labels, and put labels on new tasks, so an agent can create the workspace and the labels. The owner chose their own account ("Use my account"). That account owns the workspace, so only decision 5's "ruled out, but not enforced" limits (0007) stop the loop deleting the workspace or changing its members.

**Reopen if.** (proposed) The loop needs its own account, as kstack's Orca guide suggests, or Orca can't carry the loop's state.
