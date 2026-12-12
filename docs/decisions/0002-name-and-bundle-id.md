# 0002. Name Pillar, bundle ID `dev.kylejs.pillar`

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, introduction, NFR-14 and "Setup checklist"

**Context.** The app needs a name and a bundle ID before its first build reaches a user. A bundle ID can't change later without breaking updates and keychain items.

**Choice.** The app is Pillar. Its bundle ID is `dev.kylejs.pillar`, with automatic signing (`ios/project.yml`).

**Reason.** The name is after the British pillar box. `dev.kylejs` is the owner's bundle ID prefix for apps, and automatic signing lets the owner's release tool ship it (NFR-14).

**Reopen if.** App Store Connect refuses the name when the app's record is made. So far only a web search for mail apps of that name was done.
