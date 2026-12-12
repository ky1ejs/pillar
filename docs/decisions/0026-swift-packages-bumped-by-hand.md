# 0026. Swift packages are bumped by hand, not by Dependabot

- **Date:** 2026-12-12
- **Source:** the comment in the Dependabot config; the GRDB store task's revised criteria

**Context.** The engineering rules ask for an update bot on every pinned dependency. Dependabot's `swift` ecosystem reads only a `Package.swift`, or a committed `.xcodeproj` or `.xcworkspace` with its `Package.resolved`.

**Choice.** The Dependabot config has no `swift` entry. GRDB and later Swift packages are bumped by hand in `ios/project.yml`.

**Reason.** The project is generated from `ios/project.yml` and never committed (0024), so a `swift` entry would fail every week.

**Reopen if.** The repo has a manifest Dependabot can read: the config's comment says to bump by hand "until the repo has a manifest Dependabot can read". An open follow-up task covers committing a `Package.resolved`.
