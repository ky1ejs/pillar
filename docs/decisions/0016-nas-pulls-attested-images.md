# 0016. A merge reaches the NAS by the NAS pulling an attested image

- **Date:** 2026-12-11
- **Source:** FOUNDING.md, follow-up B; the Image workflow

**Context.** Merges to main deploy the service to the NAS.

**Choice.** On each merge, the Image workflow builds the service's image and pushes it to GitHub's container registry with a build attestation. A deploy agent on the NAS, kept in the homelab repo, polls the registry and runs only an image whose attestation says this repo's main-branch workflow built it. It restarts the mail stack alone, and puts the previous image back if the health check fails.

**Reason.** No NAS credential sits in GitHub, and nothing on the internet can reach the tailnet. A public repo's workflow can only publish an image; the NAS decides whether to run it.

**Not chosen.** A GitHub workflow that joins the tailnet and deploys directly. It is quicker to build, but it puts a tailnet key in a public repo's secrets.

**Reopen if.** (proposed) The NAS can't verify attestations, or the service moves off the NAS.
