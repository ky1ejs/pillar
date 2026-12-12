# 0006. The first goal: service, app core, sign-in and Bugger

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 4 and "Build order"

**Context.** The build has five milestones, M1 to M5.

**Choice.** The first goal covers the mail service (M1), the app core (M2), sign-in from the app and Bugger. Triage, reading and writing, and notifications on the phone are later goals. It ends when all of these hold: CI is green on main; the service's fake-Gmail tests pass; an app UI test against a fake service signs in and shows a fixture thread; a Bugger report from the app reaches Orca as a task; a merge reaches the NAS and the service's health check passes there; a TestFlight build of main installs on the owner's iPhone; and the owner signs in from the app and their own mail renders.

**Reason.** The owner: "I would expect a login flow possible via the iOS app and my emails render in the app. We should include Bugger for quick feedback to you."

**Reopen if.** Quiet notifications matter sooner: "M5 needs only M1 and M2, so it can come before triage if quiet notifications matter sooner" (FOUNDING.md, "Build order").
