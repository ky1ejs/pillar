# 0034. Video, audio and large binaries go in Git LFS, checked in CI

- **Date:** 2026-12-13
- **Source:** Kyle's request on 2026-12-13 for a CI check that every asset that should use Git LFS does; the engineering skill's `any-tech.md`, "Use Git LFS for large or regenerated binary assets"

**Context.** The rule puts large or regenerated binary assets (screenshots, video, audio) in LFS and leaves small icons in Git. Pillar had no `.gitattributes` and one binary, the 131 KiB app icon. A file committed where git-lfs isn't set up goes into Git whole, even when `.gitattributes` sends it to LFS, and nothing noticed.

**Choice.** `.gitattributes` sends video and audio to LFS by extension, whatever their size. Any other binary file of 512 KiB or more must also be in LFS, under a `git lfs track` pattern for its kind. `scripts/engineering/check-lfs.sh` fails when a file `.gitattributes` sends to LFS is stored whole, when a binary of 512 KiB or more is outside LFS, or when an LFS pointer has no `filter=lfs`. It reads blobs from the index, so its CI checkout needs no `lfs: true`. It runs from `scripts/test-scripts`, the `Scripts` workflow's job, because agents don't edit workflows; its own tests are `scripts/test-check-lfs`.

**Reason.** The size limit keeps the app icon and other small images in Git, as the rule asks, while a screenshot, a recording or a bundled database can't slip in whole. Checking the index rather than the working tree works with or without git-lfs on the machine.

**Takes effect.** Now. The first LFS file the app or service needs at build or test time also needs `lfs: true` on the checkouts in `ci.yml` and `testflight.yml`, which is a workflow change for Kyle.

**Reopen if.** A binary over the limit has to stay in Git, or the check moves to its own job in `engineering-checks.yml` (proposed).
