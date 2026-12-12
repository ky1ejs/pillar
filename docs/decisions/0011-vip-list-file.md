# 0011. The VIP list is a file in the sandbox, in Keep.md's format

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, D8; docs/service.md (`PILLAR_VIP_FILE`)

**Context.** The options were reusing the vault's `Keep.md` or keeping a separate list in the app.

**Choice.** Option A, with a change: the VIP list is a file in the service's sandbox folder, in `Keep.md`'s format (`PILLAR_VIP_FILE`).

**Reason.** The recommendation for option A: "One list, already mounted read-only for `gmail-mcp`." The change: "the sandbox can't mount the vault".

**Reopen if.** (proposed) The sandbox can read the vault, or the app needs to edit the list.
