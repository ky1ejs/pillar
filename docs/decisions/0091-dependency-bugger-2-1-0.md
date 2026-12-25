# 0091. Dependency: Bugger 2.1.0, with its app logs left off

- **Date:** 2026-12-25
- **Source:** Kyle, 2026-12-25, right after releasing Bugger 2.1.0; Bugger's source at tag `v2.1.0`
- **Supersedes:** [0023](0023-dependency-bugger.md)

**Context.** 0023 approved Bugger at 2.0.0 and said a newer release needs the owner's yes. Bugger 2.1.0 adds two things: a report can carry the app's logs, and the photo picker offers any image, not only screenshots.

**Choice.** The app pins Bugger 2.1.0. It passes Bugger no log provider, so reports carry no logs, and it keeps the photo picker turned off, as it was on 2.0.0.

**Reason.** The owner: "Also make a PR to bump Pillar's version too". The request was for the version, not for logs. Bugger sends whatever text the app hands it and doesn't redact it, and a report ends up in Orca (0041), so a log line that held mail would leave the phone. Bugger has no logs unless the app passes `logProvider`, which defaults to `nil`; `BugReportingTests` checks that Pillar's Bugger collects none.

The release was less than a day old when it was pinned. The engineering rules wait seven days so that a broken or stolen release is caught first; Bugger is the owner's own package, and the owner released this version and asked for it.

**Alternative.** Turn on logs in the same change. That needs a log that is known to hold no mail, a service that keeps text files (the intake keeps only PNG and JPEG), and the owner's yes.

**License.** MIT (`LICENSE` at `v2.1.0`, checked 2026-12-25).

**Reopen if.** (proposed) Reports need the app's logs or photos from the library, or the app needs a Bugger release newer than 2.1.0. A newer release needs the owner's yes.
