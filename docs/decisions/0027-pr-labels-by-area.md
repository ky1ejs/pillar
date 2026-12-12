# 0027. Pull requests are labelled by the area they change

- **Date:** 2026-12-12
- **Source:** Kyle's request in the loop's session on 2026-12-12 (Orca task PILLAR-50); the engineering skill's `github.md`, "Pull request labels"

**Context.** The engineering rule labels each pull request with the platforms and services it changes, but only in a repo with more than one platform or service: "A repo with one platform and one service gets nothing from them; skip it there." Pillar has one platform (the app) and one service.

**Choice.** Kyle asked for the labels anyway, so this is a departure from the rule by the owner's choice. They are set up the way the rule describes for repos that do label. `.github/labeler.yml` gives `ios` for `ios/**`, `service` for `service/**` and `ci` for `.github/**`, all one colour, from changed-files rules only. A change to only `scripts/`, `docs/`, `.loop/` or root files carries no label: the rule names one label per platform or service plus `ci` for `.github/`, and none for docs or scripts.

**Reason.** Kyle's request, in the session on 2026-12-12: "we should have an automation in place that labels PRs depending on what service/app etc. they're for, lets get that going".

**Takes effect.** The labeler only runs once the two workflows, `pr-events.yml` and `pr-labels.yml`, are on main (they are in pull request 27). Until then nothing is labelled.

**Reopen if.** Kyle withdraws the request (proposed). The repo gains a second platform or service, after which the rule applies in full and the new area needs a label and an entry in `labeler.yml` (proposed).
