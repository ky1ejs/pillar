# 0006. The first goal: service, app core, sign-in and Bugger

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 4 and "Build order"

**Context.** The build has five milestones, M1 to M5.

**Choice.** The first goal covers the mail service (M1), the app core (M2), sign-in from the app and Bugger. Triage, reading and writing, and notifications on the phone are later goals. It ends when all of these hold: CI is green on main; the service's fake-Gmail tests and an app UI test against a fake service pass; a Bugger report reaches Orca; a merge deploys to the NAS and passes its health check; a TestFlight build installs; and the owner signs in and sees their mail.

**Reason.** The owner: "I would expect a login flow possible via the iOS app and my emails render in the app. We should include Bugger for quick feedback to you."

**Reopen if.** Quiet notifications matter sooner. M5 needs only M1 and M2, so it can come before triage.
