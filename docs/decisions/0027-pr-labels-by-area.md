# 0027. Pull requests are labelled by the area they change

- **Date:** 2026-12-13
- **Source:** Kyle's request in the loop's session on 2026-12-13; the engineering skill's `github.md`, "Pull request labels"; Orca task PILLAR-50

**Context.** The repo has two areas, the service and the app. The engineering rules ask a repo with more than one platform or service to label every pull request with the ones it changes.

**Choice.** `.github/labeler.yml` gives `ios` for `ios/**`, `service` for `service/**` and `ci` for `.github/**`, all one colour, from changed-files rules only. A change to only `scripts/`, `docs/` or root files carries no label.

**Reason.** The rule gives one label per platform or service, plus `ci` for `.github/`, and no other. `scripts/` and `docs/` are not a platform or service, so they get none.

**Takes effect.** The labeler only runs once Kyle adds the two workflows, `pr-events.yml` and `pr-labels.yml` (decision PILLAR-51). Until then nothing is labelled.

**Reopen if (proposed).** The repo gains a top-level platform or service, which needs a label and an entry in `labeler.yml`; or the engineering rules change.
