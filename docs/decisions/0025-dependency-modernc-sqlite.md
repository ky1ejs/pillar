# 0025. Dependency: modernc.org/sqlite

- **Date:** 2026-12-11
- **Source:** AGENTS.md and `.loop/settings.md` (approved dependencies); docs/service.md, "Build and test"

**Context.** The service keeps its state (history id, device tokens, snoozes, delivery claims, Bugger reports) in SQLite. Otherwise it uses Go's standard library only.

**Choice.** `modernc.org/sqlite`, a pure-Go SQLite driver.

**Reason.** It is pure Go, so the image builds with CGO disabled.

**Alternative.** Alternative not recorded. No source (`FOUNDING.md`, `docs/service.md`, or the pull requests that added the service and its store) names one. Ask the owner, and record the answer here.

**Pin and updates.** v1.64.0 in `service/go.mod`, with hashes in `service/go.sum`. Dependabot's `gomod` entry proposes bumps.

**License.** BSD-3-Clause, with SQLite itself in the public domain (the module's `LICENSE` and `LICENSE-SQLITE`, checked 2026-12-12). The modules it links in are MIT or BSD-3-Clause.

**Reopen if.** (proposed) The service needs CGO anyway, or the driver stops being maintained.
