# 0036. The app and the service share one OpenAPI document; oapi-codegen and swift-openapi-generator generate from it

- **Date:** 2026-12-13
- **Source:** Kyle's answers at intake of the `openapi` goal, 2026-12-13 (Orca PILLAR-74, "Goal" and "Constraints"): "We should be using GraphQL or some declarative API for Pillar but I don't think we are between the Pillar backend and Pillar. Lets fix that." He chose OpenAPI over GraphQL and Connect, and approved the generators below. PILLAR-74's Constraints record that answer: "generator dependencies approved: oapi-codegen for the service (a build-time tool; what it generates may import its small runtime module), and Apple's swift-openapi-generator with swift-openapi-runtime and swift-openapi-urlsession for the app."

**Context.** The app and the mail service talked hand-written REST and JSON: the service's routes and types and the app's client were each written by hand, so nothing stopped the two sides drifting apart.

**Choice.** `api/openapi.yaml`, an OpenAPI 3.0.3 document, is the one definition of the endpoints the app calls (Bugger's report routes stay outside it: Bugger 2.0.0 fixes their format). Code is generated from it on both sides and committed:

- The service: [oapi-codegen](https://github.com/oapi-codegen/oapi-codegen) writes the models and a `net/http` `ServerInterface` into `service/internal/server/*.gen.go`. Its settings are in `api/go/`.
- The app (a later task of the same goal): Apple's swift-openapi-generator, with swift-openapi-runtime and swift-openapi-urlsession.

`scripts/generate-api` regenerates; `scripts/generate-api --check`, run by `scripts/test-service`, fails on stale generated code.

**Reason.** OpenAPI keeps the REST and JSON the deployed service and the TestFlight app already speak, so the wire format doesn't change, and both platforms have a maintained generator for it. GraphQL and Connect would each have needed a new protocol on both sides and a server runtime in the service.

**Alternatives.** GraphQL; Connect (protobuf). Both turned down by Kyle at intake.

**Version.** OpenAPI 3.0.3: both generators read it, and nothing in the document needs 3.1.

**Pin and updates.** oapi-codegen v2.9.0 (released 2026-11-21) is a `tool` in its own module, `api/go.mod`, with hashes in `api/go.sum`, run with `go tool`. Being in a separate module keeps it and its dependencies out of `service/go.mod` and out of the service binary. Its generated code needs only the standard library so far; its runtime module, `github.com/oapi-codegen/runtime`, is approved for when the generated routes take path or query parameters. Dependabot's `gomod` entry for `/api` proposes bumps after a 7-day cooldown. A bump that changes the generated code fails `test-service` until `scripts/generate-api` is run and its output committed on that pull request.

**License.** oapi-codegen: Apache-2.0 (the module's `LICENSE`, checked 2026-12-13). It runs at build time only and isn't linked into the service.

**Reopen if.** (proposed) A generator stops being maintained or can't express an endpoint the app needs, or the app and service move to a protocol other than HTTP and JSON.
