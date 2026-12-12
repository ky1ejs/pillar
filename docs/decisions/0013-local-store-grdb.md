# 0013. The app's local store is GRDB over SQLite

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, D10; AGENTS.md and `.loop/settings.md` (approved dependencies)

**Context.** The app keeps a local cache of threads, messages, labels, the history id and the outbox.

**Choice.** GRDB over SQLite (option A), as the Swift package `GRDB`.

**Reason.** The outbox needs explicit transactions and full-text search.

**Alternative.** SwiftData (option B).

**Pin and updates.** Exact version 7.12.1 in `ios/project.yml`. Bumped by hand: see 0026.

**License.** MIT (`gh api repos/groue/GRDB.swift/license`, checked 2026-12-12).

**Reopen if.** (proposed) SwiftData gains explicit transactions and full-text search, or GRDB stops being maintained.
