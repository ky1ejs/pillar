# 0004. Track work in Orca

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 2

**Context.** The first answer was GitHub Projects. Later the same day the owner switched.

**Choice.** Orca, with one Orca project and a `Goal:` task per goal, in a workspace for this app. The repo's GitHub Issues aren't used. The loop acts through the owner's own Orca account, not a separate loop account.

**Reason.** The owner: "okay, we're switching over to use Orca." For the account, the owner's words: "Use my account". No further reason is recorded.

**What changes.** Orca PR 236 lets Orca's MCP servers create workspaces, manage members and labels, and put labels on new tasks, so an agent can create the workspace and the labels. The owner's account owns the workspace, so nothing in Orca stops the loop deleting it or changing its members. Only decision 5's "ruled out, but not enforced" limits (0007) do.

**Reopen if.** (proposed) The loop needs its own account, as kstack's Orca guide suggests, or Orca can't carry the loop's state.
