# 0007. What the loop must not touch, and what needs the owner's yes

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 5; AGENTS.md, "Rules"

**Context.** The loop works unattended in a public repo whose merges deploy to the NAS.

**Choice.** A merge to main deploys the service to a sandbox on the NAS and sends a TestFlight build. Nothing else deploys.

- Must not change: every outbound call of the service goes through the egress allow list; no mail content in pushes, logs, pull requests or screenshots; no inbound port from the internet; no OAuth scope wider than `gmail.modify`; agent guidance stays agent-agnostic.
- Blocked: signing in to the owner's real account, running Docker against the NAS by hand, writing on the NAS outside the sandbox, registering devices.
- Asks the owner first: adding a dependency, changing OAuth scopes, changing the egress list, changing the deploy workflow or the sandbox's config.
- Out of scope: the homelab mail tools, the vault, every other NAS stack, and any Google or Apple console step.

**Reason.** The owner wanted automatic deploys to their infrastructure, made safe by a sandboxed area of the NAS. The other limits keep mail content and the owner's accounts out of a public repo and out of an unattended agent's reach.

**Reopen if.** The deploy path or the sandbox changes, or a goal needs one of the blocked steps.
