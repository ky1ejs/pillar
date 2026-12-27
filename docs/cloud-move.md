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
| Deploy (decision 0016) | The NAS pulls each merge to main | The NAS carries on; the cloud needs its own, slower route |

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

## One image, NAS or cloud

Kyle, 27 December 2026: we should still be able to run the image on the NAS. So the cloud is a second place to run the service, not a replacement, and the NAS isn't pinned to an old build.

- **One image, one set of rules.** Everything a host decides stays in environment variables and the `/data` folder, as now. `fly.toml` and the deploy job are the only Fly-specific files. The header that carries the caller's address is a setting, off by default: on the NAS nothing in front of the service vouches for it.
- **Same sign-in on both.** No permanent "no authentication on the tailnet" mode: a setting that turns off authentication is one mistake away from being on in the cloud.
- **The NAS keeps working through the change.** Kyle's installed app has no session token at first. For that gap only, `PILLAR_ALLOW_NO_SESSION=true` lets calls without one through. The service refuses to start with it unless exactly one person is invited. The homelab sets it before step 1 merges (today's image ignores a variable it doesn't know), and it is deleted from the code once his app sends a token.
- **Old data is adopted in place.** At first start the new service moves today's `pillar.db`, token and VIP list into Kyle's folder, so the NAS needs no hand migration. `PILLAR_GOOGLE_ACCOUNT` counts as an invited list of one.
- **The NAS runs every merge; the cloud runs what Kyle promotes** (D20). Once Kyle has moved, the NAS can stay on as staging with a test Google account.
- **One host at a time for each account.** Two would both return its snoozes.
- **Switching needs an address we own.** The app's address is fixed at build time. With our own hostname, moving between hosts is a DNS change; without one it is a new build. The NAS would need its own certificate for that name, since Tailscale only issues them for `ts.net`. Friends can't reach the NAS, so it is a fallback for Kyle, not for them.

## Security and encryption

### What is at stake

`gmail.modify` lets its holder [read, compose and send](https://developers.google.com/identity/protocols/oauth2/scopes) from the account. Someone with a friend's token could ask a bank or a shop for a password reset, read the mail and delete it. **A leak here is a leak of every account that friend's address can recover,** so the service has to be held to that standard, for friends who can't check it themselves.

Encryption helps with some of this and not the rest. The service works while phones are asleep, so it must be able to open the tokens by itself. Anyone who controls the running service can do the same.

| Threat | Does encryption at rest stop it? | What does |
|---|---|---|
| A copy of the volume or a snapshot leaks | Yes for tokens. **No for the database today,** see below | Sealing, with the key kept elsewhere |
| Someone takes over the Fly account | No: they can deploy code that reads the key | A separate Fly organisation, passkey sign-in, no agent or connector with access |
| Bad code reaches main (a compromised dependency, or an agent's pull request) | No | Kyle promotes each cloud release by hand |
| A bug shows one friend's data to another | No | A folder per person, and two-person tests |
| A bug lets a stranger run code in the service | No: the tokens are in reach, and code inside the process can step round the egress list, which is a check in that process | A small service that never takes mail content from the internet, and **holding less power** (D23) |
| A session token leaks from a phone | Not relevant | It can only snooze, mute and register for ids. No endpoint returns mail, and none may be added |

The approval gate doesn't cover the third row. As `docs/approvals.md` says, an agent pushing as Kyle passes as Kyle, and nobody has to have read the change. That is a fair risk with his own mailbox and not with friends'.

### What is encrypted today, and what isn't

- **In transit:** TLS everywhere. On Fly, TLS ends at Fly's proxy, which passes the request to the Machine over Fly's own encrypted network. The proxy can see one-time codes, useless without our client secret, and session tokens.
- **Sealed:** the refresh token, with AES-256-GCM.
- **Not sealed:** the token file's account address, and in `pillar.db` every sender the rules have looked up (`sent_to`) or muted (`muted_senders`), thread ids with snooze times, and bug report text. That is a partial list of who a person writes to. The VIP list is plain text too.
- **One key for everything, and no way to change it:** the file doesn't say which key sealed it, so a new key signs everyone out.

### What to change whatever we choose

1. **A random key per person,** sealed under the host's key. Destroying it makes that person's sealed data unreadable, in old snapshots too once the wrapped key has aged out of them.
2. **Key ids,** with a current and a previous host key, so the key can be changed without signing anyone out.
3. **Bind to Google's account id,** not the address, and seal the address.
4. **No addresses in the clear in the database.** The rules only ask whether an address is in the table, so a keyed hash (HMAC-SHA-256 under the person's key) does the same job. The VIP list gets sealed.
5. **Bug report text removed** once Orca has it.
6. **Host key, client secret and APNs key held apart from the volume,** and the token key also in Kyle's password manager.
7. **Pillar in its own Fly organisation.** Agent sessions have a Fly connector that can write secrets and change Machines for the apps it is bound to. Pillar must never be one of them.
8. **A practised emergency stop.** Stop the Machine, then delete the service's OAuth client in Google Cloud. Google's help says [a deleted client's existing tokens stop working](https://support.google.com/cloud/answer/15549257). Then tell the friends. Try it once on staging, because the help pages differ on whether a deleted client can be restored.
9. **A security review by someone other than the author** before the first friend signs in.

All of it uses Go's standard library.

### What friends have to trust

Kyle runs the service, so he could read their mail if he chose to change the code. Encryption can't remove that while the service holds `gmail.modify`. The privacy page should say so in those words.

## Choices for Kyle

The recommendation comes first in each. FOUNDING.md's "Open decisions" lists them as D16 to D24; each becomes a decision record once answered.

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

- **A: a folder per person,** each with its own `pillar.db`, sealed token and VIP list, plus one small shared database for people, sessions, devices and reports. A query can't return someone else's row, because the row is in another file. Removing a person deletes a folder. Kyle's database moves in, with its addresses hashed on the way.
- B: one database with an owner column on every table. The usual shape for thousands of users, but every query becomes a place to forget the filter.

Devices belong in the shared database either way. When one phone signs out of one account and into another, its APNs token has to move, or it gets the first person's pushes.

### D20: how a release reaches the cloud

- **A: a GitHub Actions job that waits for Kyle's approval.** Every merge still goes to the NAS. The cloud job deploys an image by digest, after checking its attestation as the NAS agent does, and only once Kyle approves the run. Its Fly token can deploy this one app and sits in an environment limited to main, with Kyle as required reviewer. This adds a workflow, which needs his yes in a decision record.
- B: the homelab's deploy agent pushes to Fly on Kyle's command. No cloud credential in GitHub, but nothing deploys while the homelab is off.
- Not offered: deploying every merge to friends, for the reason under "Security and encryption".

Decision 0016 kept a *tailnet* key out of GitHub because it opens the whole homelab. This token opens one app, but that app holds everyone's tokens, so the approval and the limit to main both matter.

### D21: friends' bug reports

- **A: text only from friends;** screenshots only from Kyle's account. Mail views are blacked out in screenshots, but decision 0047 lists limits.
- B: the same as Kyle's, with a line in the form saying where the screenshot goes.
- C: no in-app reports from friends; they use TestFlight's feedback.

### D22: how friends get the app

- **A: an external TestFlight group.** Friends need only an invitation. The first build goes through Apple's beta review, which probably needs an invited Google account the reviewer can use.
- B: make each friend an App Store Connect user. No review, but it gives friends access to the developer account.

### D23: how much power the service holds

- **A: try to give it read-only access to headers** (`gmail.metadata`), and settle this before any friend signs in. A breach would then expose who wrote and the subject lines, which is still serious, but nobody could read a message, send, or delete. Two jobs move to the phone. At a snooze's return time the service sends an alert, and the phone's notification extension puts the thread back. The phone also tells the service, as keyed hashes, whom the person has written to, because [Gmail refuses searches with that scope](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages/list).
- B: keep `gmail.modify`. Nothing to redesign, and snoozed mail returns even when the phone is off. A breach is as bad as described above.

A costs something real: with the phone off, a snoozed thread returns late in Gmail's web app too, which weakens FR-12. It also needs M5's extension. **It may not be possible in one sign-in:** the app itself needs `gmail.modify`, and Google may add that to the service's grant. A test account can answer that in a short trial, so do it first. If it fails, the choice is a second consent screen or B.

### D24: who can open the sealed tokens

- **A: the host's key, with the changes listed above.** The service restarts by itself. It protects leaked volumes and snapshots, not a taken-over Fly account.
- B: a key service at another provider (Google Cloud KMS). Adds a log of each use and an off switch outside Fly. A running service can still open everything, and deleting the OAuth client is already an off switch. It needs new egress hosts.
- C: each phone holds its person's key and hands it over when it connects; the service keeps it only in memory. Nothing on Fly's disks or in its secrets opens a token. But each restart stops that person's pushes and snooze returns until their phone next connects, and whoever can change the code still wins.

D23 cuts the damage from every threat in the table; D24 only changes the first two. Spend the effort on D23.

## Order of work

Each step is one or more pull requests. Steps 1 to 6 need no cloud account; step 1 needs D18, D19 and D24. Beside step 1, run D23's trial with a test Google account.

1. **People and sessions in the service.** The shared database, a folder per person, session tokens, sealing as listed under "Security and encryption", and an invited list (`PILLAR_INVITED_ACCOUNTS`, empty lets nobody in). It must run on the NAS as it merges, adopting the data there. `api/openapi.yaml` changes first; the app's client has to be regenerated on a Mac.
2. **One pipeline per person.** Start a feed, notifier and scheduler at sign-in and at boot; stop them on removal. One person's broken database or revoked token is logged and skipped, and never stops the others.
3. **Leaving.** The app's sign-out ends its session and removes its device, even when the call is delivered later. "Remove my account", and Kyle removing someone from the list, stop the pipeline, revoke the grant at Google and delete the folder.
4. **Fit for the internet.** Sign-in limits per address as well as overall; a request limit per session; idle timeouts; authenticated reports; a random id per person in the logs, never an address; and a health signal that shows how long ago each feed last succeeded.
5. **The app.** Send the session token, treat a 401 as "link again" (the Link button exists), and **check at launch that this version is still supported**. That check is a required rule in our engineering guidance for apps on other people's phones, and the app has none. It has to be in the first build a friend installs. Friends also need a screen for the VIP list, or go without one at first.
6. **Two-person tests.** Two made-up accounts through the whole service: every endpoint, each push and each snooze return reaches only its owner, and removing one leaves the other running.
7. **Staging on Fly** (after D16, D17 and D20). A separate app with its own secrets and a test Google account. Rehearse a restart, a restore from a snapshot, a rollback, a change of key and the emergency stop. Then the security review.
8. **Kyle moves,** as below, and runs on it alone for a week.
9. **Two friends,** over cellular with the homelab off, against PILLAR-255's checks. Then the rest.

**Notifications for friends depend on M5 (PILLAR-118), which hasn't started.** The service sends "New mail" with an id, and the phone-side extension that fills in the sender isn't built. PILLAR-D86, which asks for the APNs key, is still open, so pushes are probably off today. Create it once and give it to the cloud service. Steps 1 to 4 and M5 both change `main.go`, `pipeline.go` and `config`, so run one after the other. I'd do steps 1 and 2 first, so that instant delivery is built for several people from the start.

### Settings that matter on Fly

- **One Machine, always on:** `auto_stop_machines = "off"`, and deploy with high availability off. `fly launch` writes `"stop"`, which would halt polling and snooze returns whenever nobody has the app open. Two Machines would poll and push twice.
- `kill_timeout` above the service's 10-second shutdown; Fly's default is 5.
- The image runs as `nonroot` with no shell. Fly says it gives a volume to the image's user, but in old forum answers only, so check on staging that `/data` is writable.
- The APNs key is read from a file, so the secret has to be mounted as one, off the data volume.
- Snapshots kept for 14 days rather than 5. A restore needs the token key: without it, everyone signs in again.

## Kyle's cutover

By now the NAS runs the same multi-person image as the cloud. If the cloud uses a new Google project (D17), the old token can't come along, so Kyle signs in once more.

1. In the current build, wait until nothing is left to send, then sign out. Signing out clears the phone's copy of the mail and anything unsent, and takes the phone off the NAS service. Install the build that points at the cloud, but don't open it yet.
2. Stop the NAS service. From here nothing polls, so nothing can push twice.
3. Export Kyle's data on the NAS and import it in the cloud: snoozes, mutes, alerts and the VIP list. Two small `pillar-service` commands do this. They carry his personal key too, sealed again under the cloud's host key, since the hashed addresses are useless without it. Leave the token, and delete the export afterwards.
4. Open the app and sign in, which joins him to that data.
5. Check: pending snoozes are listed, a test mail pushes once, a one-minute snooze returns once.

**Rollback:** stop the cloud service, start the NAS service with its own data, and point the app back at it: a DNS change with our own hostname, otherwise the previous TestFlight build. Snoozes made after step 4 exist only in the cloud copy. List them before stopping it and set them again by hand. A thread missed there stays labelled `Snoozed` in Gmail, so a search for that label finds it.

## Not checked

- Which consent type the current Google project has. Only its owner can see it.
- Whether signing in with new Google clients makes the app fetch the whole mailbox again. Assume it does.
- Whether Bugger can take a header that changes at sign-in. The app sets its headers once, when it makes the reporter.
- Memory with several people. 512 MB is a guess to measure on staging.
