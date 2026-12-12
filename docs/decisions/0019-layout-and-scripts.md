# 0019. Layout: `service/`, `ios/`, and one script per CI job in `scripts/`

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, "Defaults the loop uses"

**Context.** CI's workflows were written before the code, and the loop can't change them.

**Choice.** The service lives in `service/`, with its `go.mod` and `Dockerfile`, and the app in `ios/`. Each CI job runs a script in `scripts/` that agents run locally too, such as `scripts/test-service` and `scripts/test-ios`. `.xcode-version` pins the Xcode release on GitHub's `xcode-27` runner. The loop adds each package manager to the Dependabot config as it arrives.

**Reason.** CI looks for those folders, and the loop can't change CI. A job and a local run then test the same thing.

**Reopen if.** The workflows change, or a third component arrives.
