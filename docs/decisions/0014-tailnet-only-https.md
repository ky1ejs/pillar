# 0014. The phone reaches the service over tailnet-only HTTPS

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, D15 and NFR-9

**Context.** The app sends snoozes, device tokens and the sign-in code to the service on the NAS.

**Choice.** Tailnet-only HTTPS (option A). Tailscale Funnel (option B) is not used.

**Reason.** The design record says "no Funnel", and the service has "no inbound port" (NFR-9).

**Reopen if.** (proposed) The phone must reach the service without the tailnet.
