# 0015. One sign-in, in the app

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, follow-up A; docs/service.md, "Sign-in"

**Context.** The app and the service both need Gmail access.

**Choice.** The owner signs in once, in the app. Google Sign-In gives the app a one-time server auth code, which it sends to the service over the tailnet. The service exchanges it for its own refresh token. This needs an iOS OAuth client beside the existing web client.

**Reason.** The owner asked for sign-in through the app. A separate `-login` on the NAS would be a second sign-in that only the owner can redo after a token expires.

**Not chosen.** A separate `-login` on the NAS for the service.

**Reopen if.** (proposed) Google stops issuing server auth codes to iOS sign-in.
