# Moving the mail service to the cloud for friends

The plan for PILLAR-255: a few invited friends use Pillar with no VPN and with the homelab off. It covers what has to change, the choices that are Kyle's, the order of work and the cutover. Written 27 December 2026 from the code at `e6d24c8`. Nothing here is built or provisioned.

**Changing host is the small part.** The image would need little change to run elsewhere. The service, though, is built for one mailbox and trusts anyone who can reach it. Put on the internet as it is, a stranger could sign their own mailbox in over Kyle's, or list and cancel his snoozes. So the order is: accounts first, public address second.

## What assumes one person, or the tailnet

| Where | Today | On a public host with friends |
|---|---|---|
| Every endpoint (`service/internal/server`) | No authentication; the tailnet is the boundary (decision 0014) | Anyone can register a device, mute, and list, set or cancel snoozes |
| Token file (`internal/auth/store.go`) | One file, one refresh token | A second person's sign-in **overwrites the first's**, and the feed carries on with the wrong mailbox |
| `PILLAR_GOOGLE_ACCOUNT` (`internal/config`) | One allowed account; unset lets any verified account in, with a warning | Needs a list, and an empty list must let nobody in |
| Database (`internal/store`) | One SQLite file; no table has an owner column | Snoozes, mutes, devices, alerts and the Gmail history id would mix |
| Feed, rules, notifier, snooze scheduler (`main.go`, `pipeline.go`) | One of each | One set per person, started and stopped as people come and go |
| VIP list (decision 0011) | One file on the data volume | One per person, and friends can't edit a file on the server |
| Sign-in limit (`internal/auth/session.go`) | 64 codes an hour for the whole service, one exchange at a time; junk codes count | A stranger can use up the hour and lock everyone out of signing in |
| Bug reports (decisions 0017, 0041) | No authentication; text and screenshots go to Kyle's Orca workspace | Open to anyone, and a friend's screenshot can show the friend's mail |
| `/healthz` | Says the process is up | Says nothing when one person's feed has stalled |
| Sign-out in the app | Removes the device; the service keeps the refresh token and goes on polling | A friend who leaves is still being read |
| Deploy (decision 0016) | The NAS pulls each merge to main | Needs a new route, and the NAS keeps pulling until it is told to stop |

What already works in our favour:

- The app reads, sends and triages against Gmail directly. The service only runs snooze returns, pushes and bug reports, so an outage doesn't stop anyone's mail.
- The app needs no VPN code removed. `PILLAR_SERVICE_BASE_URL` takes any `https` address, and it is fixed at build time, so a new address means a new build.
- The feed, rules, notifier and scheduler each take their store and Gmail client as values. A second person can be a second set, with little change inside those packages.
- The service's build, vet and tests pass on Linux.

## Google's rules

These decide who can sign in at all. They come from search results over Google's help pages; the pages themselves were blocked from the session that wrote this, so **read the linked ones before relying on them**.

- **An Internal app admits only its own Workspace organisation.** The recorded target for the current project was Internal (PILLAR-4). If that is what it is, no friend outside the domain can sign in.
- **Testing status is out.** [Test users' consent, and the refresh token with it, expires after seven days](https://support.google.com/cloud/answer/15549945).
- **External, published and unverified fits.** Google lists a [personal use exception](https://support.google.com/cloud/answer/13464323): fewer than 100 users, all known personally to you. Friends see the "unverified app" warning and click through it. The [100-user cap](https://support.google.com/cloud/answer/7454865) lasts for the project's life and can't be reset.
- **Beyond friends it gets expensive.** `gmail.modify` is a restricted scope. A verified app that can reach such data from a server needs a [security assessment every year](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification). One Google page, about another API, puts assessors' fees at $500 to $4,500.
- **The [user data policy](https://developers.google.com/terms/api-services-user-data-policy) applies whether or not the app is verified.** Friends need a short privacy page saying what the service holds.
- A friend on a work or school account may be blocked by that organisation's admin.

**What friends have to trust:** the service holds a token that can read and change each friend's mail, and Kyle runs the service. Sealing protects a leaked volume, not against whoever holds the key. The privacy page should say so in those words.

## Choices for Kyle

The recommendation comes first in each. FOUNDING.md's "Open decisions" lists them as D16 to D22; each becomes a decision record once answered.

### D16: host, region and budget

| Option | About, per month | For | Against |
|---|---|---|---|
| **A: Fly.io, one Machine and one volume, in `iad`** | $4 to $5 (512 MB shared CPU $3.30 to $3.70; 4 GB volume $0.60) | HTTPS, secrets, encrypted volumes and daily snapshots included; Orca already runs there | A volume lives on one server: a host failure means downtime, and a restore can lose up to a day |
| B: Railway | $5 minimum, usage included up to $5 | Similar to run | A second provider to learn, with nothing gained |
| C: Hetzner server with Docker Compose | about €6 | Most like the NAS; full control | Patching, TLS, firewall and backups become ours, on a machine holding friends' tokens |

A, with a limit of $10 a month. `iad` is where Orca runs; pick a European region if most friends are there. Prices are from search results and third-party pages disagree by about 10%, so check [Fly's page](https://fly.io/pricing/) before saying yes.

### D17: Google project

- **A: a new project for Pillar,** External, published, unverified. Its user cap and warning screen stay away from `gmail-mcp`'s sign-in. Kyle signs in once more.
- B: change the current project to External. Fewer steps, but it changes whatever else uses that project.

**Answer this before doing PILLAR-D89.** Gmail publishes only to a Pub/Sub topic in the project whose OAuth client asks, so a topic made in the old project would have to be made again.

### D18: how the app proves who it is

- **A: the service issues its own session token.** The app already posts a one-time Google code and the service already asks Google whose it is. The service answers with a random token, keeps only its SHA-256, and the app sends it with every call. No new host on the egress list, no new dependency, and one phone can be cut off at once.
- B: the app sends Google's ID token on every call. Nothing to store, but the service must check Google's signatures, tokens last an hour, and one phone can't be cut off early.

People are keyed by Google's account id (`sub`), not by address, since an address can change.

### D19: how people's data is kept apart

- **A: a folder per person,** each with its own `pillar.db`, sealed token and VIP list, plus one small shared database for people, sessions, devices and reports. A query can't return someone else's row, because the row is in another file. Removing a person deletes a folder. Kyle's database moves in as it is.
- B: one database with an owner column on every table. The usual shape for thousands of users, but every query becomes a place to forget the filter.

Devices belong in the shared database either way. When one phone signs out of one account and into another, its APNs token has to move, or it gets the first person's pushes.

### D20: how a merge reaches the cloud

- **A: a GitHub Actions job** deploys the image by digest, after checking its attestation as the NAS agent does. Its Fly token can deploy this one app and sits in an environment limited to main. This adds a workflow, which needs Kyle's yes in a decision record.
- B: the homelab's deploy agent pushes to Fly. No cloud credential in GitHub, but nothing deploys while the homelab is off.

Decision 0016 kept a *tailnet* key out of GitHub because it opens the whole homelab. This token opens one app. That app does hold everyone's tokens, so the environment's limit to main matters.

### D21: friends' bug reports

- **A: text only from friends;** screenshots only from Kyle's account. Mail views are blacked out in screenshots, but decision 0047 lists limits.
- B: the same as Kyle's, with a line in the form saying where the screenshot goes.
- C: no in-app reports from friends; they use TestFlight's feedback.

### D22: how friends get the app

- **A: an external TestFlight group.** Friends need only an invitation. The first build goes through Apple's beta review, which probably needs an invited Google account the reviewer can use.
- B: make each friend an App Store Connect user. No review, but it gives friends access to the developer account.

## Order of work

Each step is one or more pull requests. Steps 1 to 5 need no cloud account; step 1 needs D18 and D19.

1. **People and sessions in the service.** The shared database, a folder per person, session tokens and an invited list (`PILLAR_INVITED_ACCOUNTS`, empty lets nobody in). `api/openapi.yaml` changes first; the app's client has to be regenerated on a Mac.
2. **One pipeline per person.** Start a feed, notifier and scheduler at sign-in and at boot; stop them on removal. One person's broken database or revoked token is logged and skipped, and never stops the others.
3. **Leaving.** The app's sign-out ends its session and removes its device, even when the call is delivered later. "Remove my account", and Kyle removing someone from the list, stop the pipeline, revoke the grant at Google and delete the folder.
4. **Fit for the internet.** Sign-in limits per address as well as overall; a request limit per session; idle timeouts; authenticated reports; a random id per person in the logs, never an address; and a health signal that shows how long ago each feed last succeeded.
5. **The app.** Send the session token, treat a 401 as "link again" (the Link button exists), and **check at launch that this version is still supported**. That check is a required rule in our engineering guidance for apps on other people's phones, and the app has none. It has to be in the first build a friend installs. Friends also need a screen for the VIP list, or go without one at first.
6. **Two-person tests.** Two made-up accounts through the whole service: every endpoint, each push and each snooze return reaches only its owner, and removing one leaves the other running.
7. **Staging on Fly** (after D16, D17 and D20). A separate app with its own secrets and a test Google account. Rehearse a restart, a restore from a snapshot and a rollback.
8. **Kyle moves,** as below, and runs on it alone for a week.
9. **Two friends,** over cellular with the homelab off, against PILLAR-255's checks. Then the rest.

**Notifications for friends depend on M5 (PILLAR-118), which hasn't started.** The service sends "New mail" with an id, and the phone-side extension that fills in the sender isn't built. PILLAR-D86, which asks for the APNs key, is still open, so pushes are probably off today. Create it once and give it to the cloud service. Steps 1 to 4 and M5 both change `main.go`, `pipeline.go` and `config`, so run one after the other. I'd do steps 1 and 2 first, so that instant delivery is built for several people from the start.

### Settings that matter on Fly

- **One Machine, always on:** `auto_stop_machines = "off"`, and deploy with high availability off. `fly launch` writes `"stop"`, which would halt polling and snooze returns whenever nobody has the app open. Two Machines would poll and push twice.
- `kill_timeout` above the service's 10-second shutdown; Fly's default is 5.
- The image runs as `nonroot` with no shell. Fly says it gives a volume to the image's user, but in old forum answers only, so check on staging that `/data` is writable.
- The APNs key is read from a file, so the secret has to be mounted as one, off the data volume.
- Snapshots kept for 14 days rather than 5. The token key stays in Fly's secrets with a copy in Kyle's password manager: without it, a restored volume means everyone signs in again.

## Kyle's cutover

**The NAS follows main.** From step 1's merge it would run the multi-person service and refuse his installed app, which has no session token. Before that merge, either pin the NAS to the last single-person image (simplest) or pause its deploy agent. Both are homelab changes.

1. In the current build, wait until nothing is left to send, then sign out. Signing out clears the phone's copy of the mail and anything unsent, and takes the phone off the NAS service. Install the build that points at the cloud, but don't open it yet.
2. Stop the NAS service and turn off its deploy agent. From here nothing polls, so nothing can push twice.
3. Copy `pillar.db` and `vip.md` off the NAS. Leave the token: it belongs to the old Google clients.
4. Open the app and sign in, which creates his folder. Stop the cloud service, put the two files in the folder, start it.
5. Check: pending snoozes are listed, a test mail pushes once, a one-minute snooze returns once.

**Rollback:** stop the cloud service, start the NAS service from its pinned image with its own database, and install the previous TestFlight build. Snoozes made after step 4 exist only in the cloud copy. List them before stopping it and set them again by hand. A thread missed there stays labelled `Snoozed` in Gmail, so a search for that label finds it.

## Not checked

- Which consent type the current Google project has. Only its owner can see it.
- Whether signing in with new Google clients makes the app fetch the whole mailbox again. Assume it does.
- Whether Bugger can take a header that changes at sign-in. The app sets its headers once, when it makes the reporter.
- Memory with several people. 512 MB is a guess to measure on staging.
