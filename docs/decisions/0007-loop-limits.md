# 0007. What the loop must not touch, and what needs the owner's yes

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 5; AGENTS.md, "Rules"

**Context.** The loop works unattended in a public repo whose merges deploy to the NAS.

**Choice.** Merging deploys automatically, into a sandboxed area of the NAS. A merge to main deploys the service to the sandbox and sends a TestFlight build to the owner's internal group. Nothing else deploys. The limits are:

- **Out of scope:** `gmail-mcp`, the vault, `mailer`, every other NAS stack, and any Google or Apple console step.
- **Must not change:** every outbound call goes through the egress allow list; no mail content in pushes, logs, pull requests or screenshots; no inbound port from the internet; no scope wider than `gmail.modify`; agent guidance stays agent-agnostic.
- **Blocked outright:** signing in to the owner's real account, `docker compose` against the NAS by hand, any write on the NAS outside the sandbox, and registering devices.
- **Ruled out, but not enforced:** deleting or renaming the Orca workspace, changing its settings or members, and deleting labels, projects or tasks the loop didn't create. The loop acts as the owner, who owns the workspace, so only this rule stops it.
- **Asks the owner first:** adding a dependency, changing OAuth scopes, changing the egress list, and any change to the deploy workflow or the sandbox's config.

**Reason.** The owner: "we actually need some way to deploy automatically from the new repo to my infra. Maybe we need a new sandboxed area of the NAS to handle this safely." The source gives no separate reason for each limit.

**Reopen if.** (proposed) The deploy path or the sandbox changes, or a goal needs one of the blocked steps.
