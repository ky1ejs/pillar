# 0044. The API document leaves the schemas the service only sends open to extra fields, and keeps the ones it receives closed

- **Date:** 2026-12-14
- **Source:** Orca PILLAR-85, handed on from PILLAR-77's cold review (PR #61), under the `openapi` goal PILLAR-74. Refines decisions 0036 and 0040.

**Context.** Every schema in `api/openapi.yaml` was `additionalProperties: false`. swift-openapi-generator turns that into a decoder that throws on any key the document doesn't list. The app on TestFlight and the service deploy separately, so a service that later adds a field to an answer would make installed apps fail: an `Error` body would read as no reason (a spent sign-in code would look retryable, not a replay), and `AuthStatus` would throw.

**Choice.** The seven schemas the service only sends (`Error`, `Health`, `AuthStatus`, `NotifiedList`, `NotifiedEntry`, `SnoozeList`, `SnoozeEntry`) no longer say `additionalProperties`, so the app's generated decoders ignore keys they don't know. The schemas the service receives (`AuthCodeRequest`, `DeviceRegistration`, `MuteRequest`, `SnoozeRequest`) stay `additionalProperties: false`. The Go code is unchanged: the handlers already refuse unknown request fields themselves, and oapi-codegen writes the same structs for either setting. No hand-written JSON coding is added.

**Reason.** An unknown field in an answer is the sender's addition, and the reader can ignore it safely. An unknown field in a request is a client mistake the service should refuse. Adding a response field then needs no app release.

**Alternatives.** A tolerant hand-written decoder in `MailServiceClient.swift`: breaks decision 0040's rule of no JSON coding outside `Generated/`. A generator option to loosen decoding: swift-openapi-generator has none per schema.

**Reopen if.** (proposed) A response schema needs to refuse unknown fields, or swift-openapi-generator changes how it decodes open objects.
