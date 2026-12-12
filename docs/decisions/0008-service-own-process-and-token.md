# 0008. The service is its own process with its own sealed token

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, D5

**Context.** Homelab's `gmail-mcp` already holds a Gmail token with `gmail.modify`. The service could run inside its process, read its token file, or stand alone.

**Choice.** A new process with its own sealed refresh token (option A).

**Reason.** `gmail-mcp` is the internet-facing container that parses strangers' mail. Keep APNs keys and the device endpoint out of it.

**Reopen if.** (proposed) `gmail-mcp` stops facing the internet, or the two are merged on purpose.
