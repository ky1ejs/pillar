# 0041. Bugger screenshots go to Orca as task attachments, and leave the NAS

- **Date:** 2026-12-13
- **Source:** Kyle in an agent session on 2026-12-13, about decision PILLAR-6: "I would rather that we stored screenshots in Orca and not the NAS." Task PILLAR-46, merged in PR 25.
- **Supersedes:** [0017](0017-bugger-reports-to-orca.md)'s screenshot rule: "The service keeps the screenshots on the NAS". The rest of 0017 (the app sends each report to the service over the tailnet, and the service creates an Orca task with the typed text and a report number through Orca's task-intake API) stands.

**Context.** Under 0017 the service kept a report's screenshots on the NAS and sent none to Orca. PR 25 changed that, and this record writes the change down, as `AGENTS.md` asks of a changed decision. Orca's task-intake request takes 0 to 5 `attachment` parts beside the `task` part, PNG or JPEG, each at most 10 MiB.

**Choice.** The service sends a report's screenshots to Orca as attachments of the same request that creates its task, under the same `Idempotency-Key`. It keeps them on disk only until Orca confirms the task, then deletes them. A report that ends `failed` or `expired` has its screenshots deleted too. After that, nothing of a screenshot is on the NAS, and the screenshot route of the service is gone. No new host joins the egress list. `docs/service.md` has the details: limits at intake, the outcome of each Orca answer, and what the storage caps bound.

**Reason.** Kyle's: he would rather the screenshots were stored in Orca and not the NAS.

**What it costs.** A screenshot of the app can show real mail. It now sits in Orca's storage, which Orca runs, and no longer only on the NAS. No copy stays on the NAS to fall back on. A screenshot Orca won't take (past the 5th, not PNG or JPEG, or over 10 MiB) is counted in the task and kept nowhere. A pending report from before this change that Orca may already hold goes without its screenshots, and the screenshots of older reports that had ended are deleted.

**Not chosen.** Keeping a copy on the NAS after Orca confirms, and keeping the screenshot route to serve it.

**Reopen if.** (proposed) Orca stops offering attachments, or screenshots need to stay on the NAS again.
