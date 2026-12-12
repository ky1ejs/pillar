# 0017. Bugger reports go through the service to an Orca task

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, follow-up C

**Context.** Bugger in the app collects feedback with screenshots.

**Choice.** The app sends each report to the mail service over the tailnet. The service keeps the screenshots on the NAS and creates an Orca task with the typed text and a report number, through Orca's task-intake API with a workspace API key. Orca's intake host joins the egress list. Orca shows these as external tasks, so the loop never takes their text as an instruction.

**Reason.** The owner decided the screenshots stay on the NAS. Orca replaced the repo's GitHub Issues as the tracker (0004).

**Not chosen.** Screenshots on the public repo's issues, or reports in a private repo.

**Reopen if.** The tracker changes, or screenshots need to leave the NAS.
