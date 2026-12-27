# 0129. Forced updates are not built in the Mac app goal

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D108, option A, "Yes, start as drafted", on 2026-12-27, which approves point 7 as drafted. He wrote no words of his own, so he gave no reason of his own: the reason below is the draft's, which he approved.

**The rule.** The `engineering` rules, `any-tech.md`, "Forced updates", require that "every client installed on devices you don't control checks at launch whether its version is still supported, and shows a blocking update screen when it isn't, built in from the client's first pull request so that every build that reaches a user has it". The minimum version lives on a server you control, per platform, and the server refuses requests from an unsupported version.

**What is true.** Neither the iPhone app nor the new Mac app has the check. It needs an API change in `api/openapi.yaml` and service work, and this goal changes neither the contract nor the service.

**Choice.** The Mac app goal (PILLAR-261) does not build forced updates. This departs from the required rule, and Kyle approved the departure by approving point 7 of PILLAR-D108, which reads: "The draft leaves it out of this goal and records that as a departure you approved, to be built as its own goal before the friends beta puts Pillar on devices that aren't yours." Point 7 also offered the other way: "Say if you'd rather it be part of this goal: it adds about four tasks and touches the service." He chose option A, "Yes, start as drafted".

**Reason (the draft's).** The check needs an API change and service work, which this goal leaves alone.

**What reopens it.** Before the cloud friends beta puts Pillar on devices that aren't Kyle's, the forced update check is built as its own goal (PILLAR-D108, point 7, approved). No build goes to anyone else until then (proposed). Kyle saying he wants it inside the Mac app goal reopens it at once.
