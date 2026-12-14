# 0043. CI fails on dead code; the service is checked with Go's `deadcode`

- **Date:** 2026-12-14
- **Source:** Kyle, in an agent session on 2026-12-13, adding a rule to his engineering stack: "Dead code checking for all platforms/apps/services"; goal PILLAR-74 (its Constraints read the rule as approving the tools the `engineering` skill names for it: Go's `deadcode` and Periphery), task PILLAR-79

**Context.** Nothing checked for code that nothing uses. Refactors leave it behind, and the OpenAPI goal moves the service's routes into generated code, which is the kind of change that orphans hand-written helpers.

**Choice.** `scripts/dead-code` runs one checker per platform and fails when any finds dead code; with no argument it runs every platform it knows. This record covers the service; the app's check (Periphery) is a later task and gets its own entry in the script and job.

- The service: the Go team's [`deadcode`](https://pkg.go.dev/golang.org/x/tools/cmd/deadcode) over `service/`, with `-test`, so the tests are roots and helpers only tests use aren't reported. It reports functions no program or test reaches, not unused types, fields or constants. Generated files are left out: `deadcode` skips files marked "Code generated", and the script also drops any `*.gen.go`.
- CI: a new workflow, `.github/workflows/dead-code.yml`, with the job `dead-code-service`, on pull requests into main and pushes to main, with a read-only token. It selects its target with `scripts/ci-changed` exactly as CI's test jobs do (decision 0038): it starts and reports on every run and skips its check with a notice when the service isn't selected. `scripts/dead-code`, `scripts/test-dead-code` and the workflow select the service in `scripts/ci-changed`'s mapping; `api/go.mod`, where the tool is pinned, already selects both targets.
- Tests: `scripts/test-dead-code` runs the script on a fixture module and shows it fails naming an unreachable function, passes once it is deleted, and fails when the module doesn't load. `scripts/test-scripts` runs it where Go is on PATH.
- On main when the check was added, `deadcode -test` found nothing in the service, so nothing was deleted.

Kyle's rule is his yes to adding this one workflow, despite AGENTS.md's "Do not edit workflows under `.github/workflows`". It covers `dead-code.yml` and no other workflow. The job is not a required check yet: the ruleset is Kyle's, and the goal asks him to add `dead-code-service` and the app's job once both run on main.

**Reason.** Unused code costs every reader time and keeps dependencies alive for nothing; a check on each pull request catches it in the change that orphaned it, while its author still knows whether it is safe to delete. `deadcode` is the Go team's own tool, and it reasons from the programs' and tests' entry points (rapid type analysis), so it suits a module that builds a program.

**Alternatives.** `staticcheck`'s unused check (U1000): another dependency, and it reports unexported identifiers only, so an exported function nothing calls passes. `golangci-lint`: a large dependency for one check.

**Pin and updates.** `golang.org/x/tools/cmd/deadcode` at x/tools v0.53.0 is a second `tool` in `api/go.mod`, beside oapi-codegen (decision 0036), with hashes in `api/go.sum`. That module already required x/tools v0.53.0 through oapi-codegen, so the pin added only `golang.org/x/sys` and `golang.org/x/telemetry` to its list. Being in the tools module keeps it out of `service/go.mod` and out of the service binary: `go list -deps ./...` in `service/` lists no `golang.org/x/tools` package. `scripts/dead-code` builds it with `go tool -n deadcode` and runs it in `service/`. Dependabot's `gomod` entry for `/api` proposes bumps. The two tools share x/tools, so a bump for one can move the other: a bump that changes oapi-codegen's output fails `test-service` until `scripts/generate-api` is run.

**License.** golang.org/x/tools: BSD-3-Clause (the module's `LICENSE`). It runs at check time only and isn't linked into the service.

**Reopen if.** (proposed) The service gains code reached only through reflection or a plugin, so `deadcode` reports false findings that need many silences; or a checker that also finds unused types and constants becomes worth its dependency.
