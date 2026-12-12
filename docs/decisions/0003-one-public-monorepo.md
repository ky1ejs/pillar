# 0003. One public repo for the service and the app

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, decision 1 and D12

**Context.** The options were the service in the homelab repo with the app in a new repo, both in one new repo, or both in homelab.

**Choice.** One new public repo holds the mail service (`service/`) and the iOS app (`ios/`) from the start. The service copies what it needs from homelab's `gmail-mcp` rather than living beside it. Only the NAS sandbox and deploy agent live in homelab, which holds the NAS's config.

**Reason.** The owner preferred "a public monorepo for this new mail app from the beginning". One repo means one agent loop for both. Because it is public, fixtures, pull requests, screenshots and logs carry no real mail, token or account detail.

**Reopen if.** (proposed) Something the project needs can't be public.
