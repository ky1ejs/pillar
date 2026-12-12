# 0022. Dependency: GoogleSignIn-iOS

- **Date:** 2026-12-11
- **Source:** AGENTS.md and `.loop/settings.md` (approved dependencies); FOUNDING.md, follow-up A

**Context.** Sign-in happens in the app and hands a server auth code to the service (0015).

**Choice.** Google's `GoogleSignIn-iOS` Swift package is approved for the app. It is not on main yet.

**Reason.** Follow-up A's sign-in uses Google Sign-In to give the app a one-time server auth code for the service. No further reason is recorded.

**Alternative.** Alternative not recorded.

**License.** Apache-2.0 (`gh api repos/google/GoogleSignIn-iOS/license`, checked 2026-12-12).

**Reopen if.** (proposed) Google retires the SDK or its server auth code flow.
