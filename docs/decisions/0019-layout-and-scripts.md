# 0019. Layout: `service/`, `ios/`, and one script per CI job in `scripts/`

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, "Defaults the loop uses"

**Context.** CI's workflows look for these folders, and the loop can't change the workflows (FOUNDING.md, "Defaults the loop uses").

**Choice.** The service lives in `service/`, with its `go.mod` and `Dockerfile`, and the app in `ios/`. Each CI job runs a script in `scripts/` that agents run locally too, such as `scripts/test-service` and `scripts/test-ios`. `.xcode-version` pins the Xcode release on GitHub's `xcode-27` runner. The loop adds each package manager to the Dependabot config as it arrives.

**Reason.** "CI looks for those folders and the loop can't change CI." Each job calls the same script agents run, so a job and a local run test the same thing (the CI workflow's header).

**Reopen if.** (proposed) The workflows change, or a third component arrives.
