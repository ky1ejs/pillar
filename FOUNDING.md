# Pillar: founding doc

Build a Gmail client for one person: a full iOS app, with a homelab service that decides notifications and runs snooze. Kyle chose on 11 December to build the full client from the start, with no sidecar stage. Drafted from the decision record "DR 2026-11-15 Own Gmail client for iOS", the notes "Mail clients compared" and "Mail Client", the homelab repo and the kstack agent-loop plugin. Items marked (inferred) or (proposed) are not Kyle's words. The app is called Pillar, after the British pillar box; Kyle chose the name on 11 December. Nothing is built yet.

This file is the founding doc's current copy. It was first written on 11 December 2026 outside this repo; that copy and one in Kyle's notes are kept as they stood when this file was added. Kyle's email addresses and mail domain are left out because the repo is public.

## Founding pitch

No existing client gets Kyle's six wants right at once, so build one for him alone.

- **Who it is for:** Kyle alone, on one Gmail account, his main address. His personal Gmail address forwards into it and is a send-as alias.
- **Why build:** "Every client I've tried gets something wrong." Spark is "slow, buggy and pushes AI". Gmail's app has no Focus filter. Outlook is "clunky" and shows ads. Apple Mail is "mostly good", but its swipes trigger poorly, snoozed mail stays in the inbox, aliases are added by hand, bulk triage syncs slowly, and search floods with archived mail.
- **What it replaces:** Apple Mail on the iPhone, the whole app.
- **What success looks like**, in Kyle's order:
  1. Notifications "only for important mail", by his rules, with Focus filters.
  2. "Snooze that takes mail out of the inbox" until it comes back.
  3. Swipes that trigger "on the first try".
  4. Sending from his personal Gmail address, "picked up from Gmail automatically".
  5. "The basics done well."
  6. Speed and offline: "one of the things to get really right".
- **Not in the first version** (Kyle's list): "other providers, multiple accounts, AI summaries, send later, unified inbox, a Mac app".

## Approach

Build the full client in one go, with the homelab service as its notification and snooze backend. Kyle chose this on 11 December: "I don't want to go with a sidecar first." The decision record had leaned toward a small sidecar app first.

- **What it fixes:** all six wants, including swipes, wrong mail on tap, slow bulk triage, alias pickup, search scope, speed and offline.
- **Kyle's estimate:** "22 to 34" focused days, "about 4 to 6 weeks", for the whole build including the service, "before AI-agent speed-ups".
- **What it costs (inferred):** Apple Mail's noisy notifications and snooze stay as they are until the new app can replace it. The sidecar would have fixed those two in "about 6 to 9 days".
- **Where it lands:** the app talks to Gmail directly. The homelab service decides notifications and runs snooze, so mail keeps working when the NAS is down.
- **Outside check:** Mimestream for iOS is in TestFlight beta. It is Gmail API native. It needs a paid plan ($49.99 a year, six months paid). Its features are unpublished. Kyle: "A finished Gmail-native client would beat any first version of mine."
- **Before starting** (Kyle's two checks): confirm his mail domain is on Google Workspace, and check which consent type the `gmail-mcp` Cloud project uses.

### Build order (proposed)

| Milestone | Delivers | Requirements |
| --- | --- | --- |
| M1 | Homelab mail service: change feed, rules, snooze scheduler and APNs sender, tested against a fake Gmail | FR-1 to FR-5, FR-8, FR-9, FR-11 to FR-13 |
| M2 | App core: sign-in, local store, sync, inbox and thread views | FR-20, FR-31 to FR-34 |
| M3 | Triage: swipes, tap accuracy, bulk actions, snooze picker and list, offline outbox | FR-15 to FR-19, FR-35 to FR-38 |
| M4 | Reading and writing: HTML, attachments, compose, aliases, search | FR-21 to FR-30 |
| M5 | Notifications on the phone: extension, actions, Focus filter, badge | FR-6, FR-7, FR-10, FR-39, FR-40 |

The first loop goal covers M1 and M2, plus sign-in from the app and Bugger (decision 4 below). M3 to M5 are later goals. M5 needs only M1 and M2, so it can come before triage if quiet notifications matter sooner.

## Functional requirements

Each requirement states an observable check. Source is the decision record's must-have number (MH-n), its design section (DR), the comparison note (CMP), or inferred. FR-14, snoozing from Apple Mail by label, was dropped on 11 December with the sidecar.

### Notifications

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-1 | The service pushes only for new inbox mail its rules pass. Check: a Promotions mail from an unknown sender produces no alert. | MH-1 |
| FR-2 | A VIP sender, or a reply in a thread Kyle wrote in, notifies as time-sensitive. Check: it breaks through a Focus that allows time-sensitive alerts. | DR rule 1 |
| FR-3 | A sender Kyle has emailed before notifies at normal level. Check: send from such an address, get a normal alert. | DR rule 2 |
| FR-4 | Promotions, Social, Forums, Updates and no-reply senders stay silent. Sign-in codes and bookings are the exception. Check: a sign-in code from a no-reply address still alerts. | DR rule 3 |
| FR-5 | The APNs payload holds only a message id. Check: log the payload; it has no sender, subject or body. | DR |
| FR-6 | A Notification Service Extension fetches sender and subject on the phone. Check: the alert shows both with the NAS log showing only an id sent. | DR |
| FR-7 | Notification actions archive or snooze without opening the app. Check: act from the lock screen, then see the change in Gmail web. | DR |
| FR-8 | "Less like this" mutes the sender. Check: later mail from that sender produces no alert. | DR |
| FR-9 | A weekly list shows what notified. Check: the list matches the service log for the week. | DR |
| FR-10 | Tapping a notification opens its thread from the local cache. Check: tap in airplane mode; the thread opens. | DR |

### Snooze

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-11 | Snoozing removes INBOX and adds a `Snoozed` label. Check: the thread leaves the inbox in Gmail web. | MH-2 |
| FR-12 | At the return time the service adds INBOX, removes `Snoozed` and pushes. Check: the thread reappears in every client and one alert arrives. | DR |
| FR-13 | After downtime the service returns every overdue snooze on start. Check: stop the service past a return time, start it, see the thread return. | DR |
| FR-15 | The app lists snoozed threads with return times and can cancel one. Check: cancel, and the thread is back in the inbox at once. | DR ("a snooze list"); cancel is inferred |
| FR-16 | The app's snooze picker archives locally first, then tells the service. Check: the row leaves the list before any network reply. | DR |

### Inbox and swipes

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-17 | Swipe one way archives, the other deletes, "triggering on the first try". Check: a scripted UI test of swipes passes every run; Kyle confirms on a device. | MH-3 |
| FR-18 | Tapping a row opens that row's mail, never another. Check: tap during a sync; the opened thread id equals the tapped row's id. | CMP, 28 Nov |
| FR-19 | Bulk triage sends one `messages.batchModify` for each compatible label change of up to 1,000 message IDs. A new reply can split bulk Trash into two batches: Trash for eligible originals and Archive for originals in the thread with the protected reply (PILLAR-D82 A). Check both payloads and that the reply stays in the inbox. Archive 250 threads and verify other clients show it within the NFR-3 target. | DR |
| FR-20 | Mail is shown as threads. Check: a reply appears inside its thread, not as a new row. | MH-5 |

### Aliases and compose

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-21 | The From picker is filled from `settings.sendAs.list`, verified aliases only. Check: his personal Gmail address appears with no manual setup. | MH-4 |
| FR-22 | A reply defaults to "whichever address the mail was sent to". Check: reply to mail sent to the personal address; From is the personal address. | DR |
| FR-23 | After a send, the app reads back the `From` Gmail used and flags a mismatch. Check: a test with an unverified alias is refused before sending. | DR (gmail-mcp's guard) |
| FR-24 | Reply, forward and attachments work. Check: send each to a test address and compare the received mail. | MH-5 |

### Reading and HTML

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-25 | HTML mail renders in a `WKWebView`. Remote images load over https without a tap; likely tracking pixels (an image declared 1 by 1 or smaller or hidden, or from a tracker host on the repo's list) and all other remote content stay blocked. Check: a mail with a tracking pixel and a real image loads the image and makes no request for the pixel. | MH-5; Kyle, 2026-12-20 (PILLAR-D55) |
| FR-26 | Scripts in mail never run. Check: a test mail with a script changes nothing on screen. | Inferred from "renders safely" |
| FR-27 | Attachments open and inline images show. Check: a fixture set of odd mails renders without a blank body. | MH-5, DR "long tail" |

### Search

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-28 | Search excludes archived mail by default. Check: an archived thread is absent from default results. | MH-6, CMP 11 Dec |
| FR-29 | One switch widens search to All Mail. Check: the archived thread then appears. | Inferred |
| FR-30 | Search works offline over cached mail. Check: in airplane mode a cached thread is found. | Inferred from MH-6 |

### Sync and offline

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-31 | A first run does a full sync into the local store. Later syncs use `history.list` from the stored history id. Check: after the first run, a later sync makes only `history.list` and message fetch calls. | DR |
| FR-32 | A 404 from `history.list` triggers a full sync without user action. Check: force a stale history id in a test. | DR |
| FR-33 | A silent push from the service starts a background sync. Check: mail is in the list on the next open, with no spinner. | DR |
| FR-34 | "Any mail already on the phone can be read" offline. Check: open cached threads in airplane mode. | MH-6 |
| FR-35 | Archive, delete, label, snooze and send all work offline and queue. Check: do each in airplane mode; the UI updates at once. | MH-6 |
| FR-36 | The queue is "sent when the app is back online". Check: reconnect; Gmail web shows every queued change and the sent mail. | MH-6 |
| FR-37 | The queue survives the app being killed. Check: queue offline, force quit, reconnect, relaunch; all actions apply once. | Inferred |
| FR-38 | Mail works with the NAS unreachable. Check: stop the service; read, triage and send still work. | DR |

### Focus

| ID | Requirement and check | Source |
| --- | --- | --- |
| FR-39 | A Focus filter (`SetFocusFilterIntent`) can "mute everything but chosen senders or labels". Check: with a work Focus on, only allowed mail alerts. | MH-1, DR |
| FR-40 | The app has its own icon badge, separate from other mail. Check: the badge counts only this app's inbox. | Inferred from "Mail Client" note |

## Non-functional requirements

Kyle's sources give no numeric speed targets. Every number below is (proposed) unless quoted.

| ID | Area | Requirement | Source |
| --- | --- | --- | --- |
| NFR-1 | Speed | "Opening the app and a mail is instant from the local cache." Cold launch to a usable inbox under 1 second; cached thread open under 200 ms (both proposed). | MH-6 |
| NFR-2 | Speed | No list or thread view waits on the network when data is cached. Check: views render in airplane mode. | MH-6 (inferred check) |
| NFR-3 | Speed | New mail reaches a notification within the poll interval. The DR starts at "every 30 seconds". Proposed target: 60 seconds end to end. | DR |
| NFR-4 | Offline | The outbox loses no action and applies none twice. See the outbox design under High-level architecture. | MH-6 (inferred) |
| NFR-5 | Privacy | "No mail content passes through Apple." APNs carries ids only. | DR |
| NFR-6 | Privacy | The service can reach only Google and Apple hosts, through an egress allow list. | DR |
| NFR-7 | Privacy | Any later model that reads mail runs on the mac studio, "so mail content stays on the tailnet". | DR |
| NFR-8 | Reliability | "If it's down, notifications and returns wait; mail itself doesn't." | DR |
| NFR-9 | Reliability | The service has "no inbound port". The app reaches it over Tailscale only. | DR |
| NFR-10 | Security | Service token sealed on disk as in `gmail-mcp` (AES-256-GCM, bound to the account). App token in the iOS Keychain (proposed). | DR, `gmail-mcp/store.go` |
| NFR-11 | Security | Scopes: `gmail.modify` and no wider. No `mail.google.com`, no `gmail.settings.*` writes. | DR; second half inferred |
| NFR-12 | Security | Sign-in must not expire weekly. That rules out an External app in Testing status. | DR |
| NFR-13 | Distribution | TestFlight builds expire after 90 days, "so a scheduled rebuild (the Mac Studio could do it)". | DR |
| NFR-14 | Distribution | Bundle ID prefix `dev.kylejs`. Automatic signing, so the mac studio's `app-store` tool can ship it. | Kyle's convention; `docs/mac-studio.md` |
| NFR-15 | Cost | Gmail quota "is no constraint": polling "uses 4 units a minute" of 6,000. The Apple developer account exists. No other cost is stated in the sources. | DR |

## High-level architecture

The app talks to Gmail directly; the homelab service only decides notifications and runs snooze. That split keeps mail working when the NAS is down.

### Components

| Component | Runs on | Does | Calls |
| --- | --- | --- | --- |
| iOS app UI | iPhone | Inbox, thread, compose, snooze list, settings | Local store only |
| Local store | iPhone | SQLite cache of threads, messages, labels, history id, outbox | n/a |
| Sync engine | iPhone | Full sync, then `history.list`; writes the store | Gmail API |
| Outbox | iPhone | Queues and replays every write | Gmail API, mail service |
| Notification Service Extension | iPhone | Turns an id-only push into sender and subject | Gmail API |
| Focus filter intent | iPhone | Stores per-Focus allowed senders and labels | Local store (App Group) |
| Mail service | NAS (Go, Docker) | Change feed, notification filter, snooze scheduler, APNs sender, device registration | Gmail API, APNs |
| Gmail API | Google | Source of truth for mail and labels | n/a |
| APNs | Apple | Carries id-only pushes | iPhone |
| Google OAuth | Google | Two clients: iOS (app) and Desktop (service `-login`) | n/a |

Everything ships in one app. The mail service is built first (milestone M1), because notifications and snooze returns depend on it.

### What is reused from the homelab repo

| From | Reused | State today |
| --- | --- | --- |
| `gmail-mcp/egress.go` | Allow-list HTTP transport | Lists three Google hosts. The service adds Apple's APNs host. |
| `gmail-mcp/store.go`, `login.go` | Sealed token store, loopback `-login`, scope and account checks | `-login` already accepts `gmail.modify` when `SWEEP_LABEL` is set. |
| `gmail-mcp/mime.go` | MIME builder with header-injection checks, HTML-to-text | Go only. The iOS app needs its own (inferred). |
| `gmail-mcp/gmail.go` | Send-as check and read-back of the `From` used | As the DR says. |
| `gmail-mcp/labeller.go` | "Has Kyle ever written to this sender" check (`wroteTo`), keep list from `Keep.md` | New since the DR. Matches DR rule 2 and the VIP list (inferred). |
| `mailer/` | Same token-sealing pattern with a send-only scope | Not needed by the service (inferred). |
| `vault-mcp/` | The Go, Docker and Tailscale shape | The service needs no Funnel and no WorkOS (inferred). |

**The DR is out of date on one point.** It says `gmail-mcp` "holds a refresh token for `gmail.readonly` and `gmail.compose` only, and its `-login` refuses any other scope by design". The code now asks for and accepts `gmail.modify` when `SWEEP_LABEL` is set (`gmail-mcp/google.go:30-44`). A digest sweep and a digest labeller use it on timers. No MCP tool can label, archive or trash. Open decision D5 covers what follows from this.

### Data flows

**New mail to notification**

1. The service polls `history.list` every 30 seconds from its stored history id.
2. For each new INBOX message it reads metadata and labels, then applies the rules.
3. For a pass, it sends APNs a payload with the message id and interruption level.
4. The extension fetches sender and subject from Gmail with the app's own token.
5. iOS applies the Focus filter before showing the alert. (Proposed: the extension reads the active filter from the App Group and drops disallowed alerts.)

**Snooze to return**

1. The app removes INBOX and adds `Snoozed` through Gmail, so the row leaves at once.
2. The app posts thread id and return time to the service over Tailscale.
3. The service stores the row. At the time it adds INBOX, removes `Snoozed` and pushes.
4. On start the service runs every overdue row.
5. If the service is unreachable, the snooze request waits in the outbox (proposed). The thread stays labelled `Snoozed` meanwhile.

**Offline archive to Gmail**

1. The app applies the change to the store and appends an outbox row in one transaction.
2. The UI reads the store, so the row leaves the inbox at once.
3. On reconnect the outbox replays in order, then the sync engine runs `history.list`.

**Open app to sync**

1. The UI renders from the store with no network call.
2. The outbox drains first, so local changes are not overwritten.
3. The sync engine calls `history.list`. A 404 triggers a full sync.
4. Message bodies for new inbox mail are fetched in the background.

### Outbox design (proposed)

All of this is a proposal for review. None of it is in Kyle's sources beyond "a queue that is sent when the app is back online".

- **Shape:** one SQLite table. Each row has a client-made id, action type, target thread or message ids, payload, created time, attempt count and state.
- **Ordering:** strict order per thread; different threads may run in parallel. A send is its own lane.
- **Coalescing:** queued label changes of the same kind merge into one `batchModify`. An archive followed by an un-archive cancels out before sending.
- **Idempotency for label actions:** adding or removing a label is naturally repeatable, so a retry is safe.
- **Idempotency for send:** the app sets its own `Message-ID` header. Before a retry it searches Gmail for that id (`rfc822msgid:`) and skips the send if found.
- **Retry:** network errors and 429 or 5xx back off and retry. A 4xx other than 404 parks the row and tells the user. An expired token pauses the whole queue until sign-in.
- **Conflict rule:** the user's latest intent wins for labels. If the thread is gone (404), drop the row. If a queued delete meets a thread with a newer message, archive the old messages and keep the thread in the inbox.
- **Sync interplay:** `history.list` results for a thread with pending outbox rows are stored but shown through the pending overlay, so the UI does not flicker.
- **Snooze requests:** queued the same way, addressed to the service. The service treats a repeat of the same thread and time as one snooze.

## Open decisions

Each has a recommendation. D5 to D10 and D15 were decided on 11 December 2026; the rest are still open. D16 to D24 were added on 27 December 2026.

| ID | Decision | Options | Recommendation |
| --- | --- | --- | --- |
| D1 | What to build first | Decided 11 December: the full client, with no sidecar stage. | Mimestream's beta is still worth a look alongside, since it costs a subscription and no build time. |
| D3 | Consent screen type | A: Internal, if his mail domain is on Workspace. B: External, published and unverified. Testing status is ruled out. | A if the Workspace check passes. It is Kyle's first "before starting" item and is still unchecked. |
| D4 | Which Cloud project | A: the `gmail-mcp` project. B: a new project. | A if that project is Internal, as the DR says. Its README still says "Not verified here". |
| D5 | Does the service share `gmail-mcp`'s process or token? | A: new process, own sealed token (the DR's plan). B: add the service's timers inside `gmail-mcp`. C: new process reading `gmail-mcp`'s token file. | A. `gmail-mcp` is the internet-facing container that parses strangers' mail. Keep APNs keys and the device endpoint out of it. The DR's stated reason no longer holds, but this one does. **Decided 11 December 2026 (answers on PILLAR-1): A, new process with its own sealed token.** |
| D6 | How the labeller and the notification filter fit | A: service ignores mail carrying the Digest label. B: fold the labeller into the new service later. | A now (proposed). The labeller already sorts digest mail on a timer, and the service polls every 30 seconds, so it may see digest mail before the labeller does. One shared rule set avoids the two disagreeing. **Decided 11 December 2026 (answers on PILLAR-1): A, the service ignores mail carrying the Digest label.** |
| D7 | Use Gmail's `IMPORTANT` as a signal? | A: keep DR rule 2 as written. B: drop it. | B (inferred). On 10 December the homelab stopped trusting it: "Gmail guesses it and puts it on plenty of shop mail." **Decided 11 December 2026 (answers on PILLAR-1): B, drop Gmail's `IMPORTANT` as a signal.** |
| D8 | VIP list source | A: reuse the vault's `Keep.md`. B: a separate list in the app. | A to start (proposed). One list, already mounted read-only for `gmail-mcp`. **Decided 11 December 2026 (answers on PILLAR-1): A, with a change: the VIP list is a file in the sandbox folder, in Keep.md's format, because the sandbox can't mount the vault.** |
| D9 | Change feed | A: poll every 30 seconds. B: Pub/Sub watch with a pull subscription. | A, as the DR says: "Pub/Sub ... later if 30 seconds feels slow." **Decided 11 December 2026 (answers on PILLAR-1): A, poll every 30 seconds.** |
| D10 | Local store | A: GRDB over SQLite. B: SwiftData. | A (proposed). The outbox needs explicit transactions and full-text search. The DR names both and picks neither. **Decided 11 December 2026 (answers on PILLAR-1): A, GRDB.** |
| D11 | Swipe implementation | A: SwiftUI swipe actions. B: UIKit table swipe actions. | Start with A and test FR-17; the DR allows B "if SwiftUI's prove as fiddly". |
| D12 | Repo layout | A: service in `homelab`, app in a new repo. B: both in one new repo. C: both in `homelab`. | B, decided 11 December: one new public repo for the service and the app. See decision 1 under Decisions for the agent loop. |
| D14 | Local model for borderline mail | A: rules only. B: add a mac studio model. | A. The DR says "Later, and only if rules aren't enough." |
| D15 | How the phone reaches the service | A: tailnet-only HTTPS (Tailscale serve). B: Funnel. | A. The DR says "no Funnel". The Tailscale tag and ACL are new work (inferred). **Decided 11 December 2026 (answers on PILLAR-1): A, tailnet-only HTTPS.** |
| D16 | Cloud host, region and budget | A: Fly.io, one Machine in `iad`. B: Railway. C: a Hetzner server. | A, at about $5 a month with a $10 limit. D16 to D24 are for the friends beta (PILLAR-255); `docs/cloud-move.md` has the reasons. |
| D17 | Google project for the friends beta | A: a new project, External, published and unverified. B: change the current one to External. | A. Answer it before setting up Pub/Sub (PILLAR-D89). |
| D18 | How the app proves who it is to the service | A: a session token the service issues at sign-in. B: Google's ID token on every call. | A. |
| D19 | How people's data is kept apart | A: a folder and database per person. B: one database with an owner column. | A. |
| D20 | How a release reaches the cloud | A: a GitHub Actions job that waits for Kyle's approval. B: the homelab's deploy agent, on his command. | A. The NAS still gets every merge. It adds a workflow, so it needs Kyle's yes. |
| D21 | Friends' bug reports | A: text only. B: the same as Kyle's, screenshots included. C: none. | A. |
| D22 | How friends get the app | A: an external TestFlight group. B: App Store Connect users. | A. |
| D23 | How much Gmail access the service holds for friends | A: headers only (`gmail.metadata`), with the phone returning snoozes. B: `gmail.modify`, as now. | A, if a trial with a test account shows Google allows it. |
| D24 | Who can open the sealed tokens | A: the host's key, with a key per person under it. B: a key service at another provider. C: a key each phone holds. | A. |

D2 (whether speed and offline justify the full client) and D13 (snoozing from Apple Mail) were dropped on 11 December with the sidecar.

## Decisions for the agent loop

Kyle answered all five on 11 December. His words are quoted under each. The answers raised three follow-up calls, listed after decision 5. Kyle kept the proposed answer on all three the same day: "Keep the defaults". Follow-up D, on approvals, came later that day.

### Decision 1: where the code lives (decided)

> "I would prefer to have a public monorepo for this new mail app from the beginning."

**Decided:** one new public repo holds the mail service and the iOS app from the start. One repo means one loop for both.

**What changes:** the service no longer goes in `ky1ejs/homelab`, and it copies what it needs from `gmail-mcp`. Because the repo is public, fixtures, pull requests, screenshots and logs carry no real mail, token or account detail. Only the NAS sandbox and deploy agent from follow-up B live in homelab, because homelab holds the NAS's config.

### Decision 2: tracker (decided, then changed to Orca)

> "let’s try GH projects"

Later on 11 December:

> "okay, we're switching over to use Orca."

**Decided:** Orca, in place of GitHub Projects. Each goal is one Orca project with a `Goal:` task, in an Orca workspace for the mail client. kstack's Orca guide, merged in kstack PR 17, says how the loop uses it. The repo's GitHub Issues aren't used.

**What changes:** Orca PR 236, merged on 11 December, lets Orca's MCP servers create workspaces, manage members and labels, put labels on new tasks and filter by them. So an agent can create the workspace and the labels. MCP acts as the signed-in account with that account's workspace role, and API keys don't reach MCP tools. Orca sends no notification when a decision is assigned, so the loop asks at intake how Kyle wants to hear about decisions.

**Orca account (decided 11 December):** "Use my account". The loop signs in to Orca as Kyle, through the Orca connector that all his Claude Code sessions share, so everything it does in Orca shows as Kyle. That account owns the workspace, so nothing in Orca stops the loop deleting the workspace or changing its members. Decision 5's limits rule that out instead. kstack's Orca guide suggests a separate loop account; this repo doesn't use one.

### Decision 3: where the loop runs (decided)

> "the Mac Studio via remote control. We can have CI for this project for free via GitHub infra I believe if it’s public."

**Decided:** a Remote Control session on the mac studio. CI runs on GitHub's own runners.

**On free CI:** GitHub's billing page (read 11 December) says standard GitHub-hosted runners are free in public repos. It doesn't name macOS, but the standard macOS runners are standard runners, so the iOS build and tests should cost nothing (inferred).

**What changes:** the mac studio's own CI runners stay off this repo. A self-hosted runner on a public repo can run code from anyone's pull request.

### Decision 4: what done means for the first goal (decided)

> "I would expect a login flow possible via the iOS app and my emails render in the app. We should include Bugger for quick feedback to you."

**Decided:** the first goal covers the service (M1), the app core (M2), sign-in from the app and Bugger. Triage, reading and writing, and notifications on the phone (M3 to M5) become later goals. The loop stops only when each check passes:

1. CI is green on main: `go test -race ./...` for the service, and the iOS tests on GitHub's macOS runner.
2. The service's fake-Gmail tests pass: a snooze returns, overdue snoozes run on start, the APNs payload holds only an id and a level, a request off the allow list is refused, and DR rules 1 to 3 hold on fixture mail.
3. An app UI test against a fake service signs in and shows a fixture thread.
4. A Bugger report sent from the app reaches Orca as a task, handled as follow-up C says.
5. A merge to main reaches the NAS through follow-up B's deploy, and the service's health check passes there.
6. A TestFlight build of main installs on Kyle's iPhone.
7. Kyle's check: he signs in from the app on his iPhone and his own mail renders. This is his check, not a command.

The first real notification moves to the notifications goal.

### Decision 5: what the loop must not touch, and what needs a yes (decided)

> "we actually need some way to deploy automatically from the new repo to my infra. Maybe we need a new sandboxed area of the NAS to handle this safely."

**Decided:** merging deploys automatically, into a sandboxed area of the NAS. Follow-up B holds the design. The limits become:

- **Out of scope:** `gmail-mcp`, the vault, `mailer`, every other NAS stack, and any Google or Apple console step.
- **Must not change:** every outbound call goes through the egress allow list; no mail content in pushes, logs, pull requests or screenshots; no inbound port from the internet; no scope wider than `gmail.modify`; agent guidance stays agent-agnostic.
- **Blocked outright:** signing in to Kyle's real account, `docker compose` against the NAS by hand, any write on the NAS outside the sandbox, and registering devices.
- **Ruled out, but not enforced:** deleting or renaming the Orca workspace, changing its settings or members, and deleting labels, projects or tasks the loop didn't create. The loop acts as Kyle, the workspace's owner, so only this rule stops it.
- **Asks Kyle first:** adding a dependency, changing OAuth scopes, changing the egress list, and any change to the deploy workflow or the sandbox's config.
- **What deploys:** a merge to main deploys the service to the sandbox and sends a TestFlight build to Kyle's internal group. Nothing else deploys.

### Follow-up A: one sign-in for the app and the service (decided)

**Decided:** Kyle signs in once, in the app. Google Sign-In gives the app a one-time server code, which it sends to the service over the tailnet. The service swaps it for its own refresh token. That replaces running `-login` on the NAS. It needs a new iOS OAuth client beside the existing web client, which the service keeps using.

**Why:** Kyle asked for sign-in through the app. A separate `-login` on the NAS would be a second sign-in that only he can redo after a token expires.

**Not chosen:** keep a separate `-login` on the NAS for the service.

### Follow-up B: how a merge reaches the NAS (decided)

**Decided:** the NAS pulls, and GitHub never reaches in.

- On each merge, a GitHub Actions workflow builds the service's image and pushes it to GitHub's container registry with a build attestation. That workflow is `.github/workflows/image.yml`; it publishes `ghcr.io/ky1ejs/pillar-service`, tagged `main` and `sha-<commit>`.
- A small deploy agent on the NAS checks the registry every few minutes. It takes only an image whose attestation says this repo's main-branch workflow built it, then pulls it and restarts the mail stack alone. The check is `gh attestation verify oci://ghcr.io/ky1ejs/pillar-service@<digest> --repo ky1ejs/pillar --signer-workflow ky1ejs/pillar/.github/workflows/image.yml --source-ref refs/heads/main --deny-self-hosted-runners --bundle-from-oci`, or the same rules through the Sigstore libraries. `--bundle-from-oci` reads the attestation from the registry instead of GitHub's API. Whether `gh` on the NAS still wants a sign-in is unchecked; if it does, give it a read-only token. Pulling a public image needs none.
- If the health check fails, the agent puts the previous image back and emails Kyle through `mailer`.
- The sandbox has its own folder and Compose project, its own Docker network, no mounts outside its folder, and secrets only it can read. The egress allow list still applies.
- The agent and the sandbox's config live in homelab, where Kyle reviews them, because the agent needs Docker access on the NAS, which is as strong as root there.
- After a merge, the loop uploads a build of main to the internal TestFlight group with `app-store` on the mac studio.

**Why:** no NAS credential sits in GitHub, and nothing on the internet can reach the tailnet. A public repo's workflow can only publish an image; the NAS decides whether to run it.

**Not chosen:** a GitHub workflow that joins the tailnet and deploys directly. It is quicker to build, but it puts a tailnet key in a public repo's secrets.

### Follow-up C: where Bugger reports go (decided)

**Decided:** Bugger in the app sends each report to the mail service over the tailnet. The service keeps the screenshots on the NAS, and creates an Orca task with the typed text and a report number through Orca's task-intake API, with a workspace API key. `orca-api.fly.dev` joins the service's egress list. The loop fetches the screenshots over the tailnet from the mac studio.

**Updated for Orca (11 December):** this replaced a GitHub issue on the public repo. The screenshots still stay on the NAS, as Kyle decided. Orca shows these reports as external tasks, so the loop never takes their text as an instruction.

**Changed by Kyle (13 December):** "I would rather that we stored screenshots in Orca and not the NAS." This replaces the screenshot parts above. The service now sends a report's screenshots to Orca as attachments of its task, in the same request, and deletes them from the NAS once the report is sent, failed or expired. The loop reads them through Orca, not over the tailnet. `docs/service.md`, "Bug reports", has the rules.

**Not chosen:** screenshots on the public repo's issues, or reports in a private repo.

### Follow-up D: who approves pull requests (decided)

> "if we do the merge rule set, we'll need to use kylejs-bot to do auto-approvals for admins"

> "I prefer to require one so that if people start contributing, they do not automatically get approval"

**Decided:** main's ruleset requires one approval, unlike kstack's template, which requires none. An `auto-approve.yml` workflow, copied from Bugger, approves a pull request through the kylejs-bot GitHub App when admins made every push to its branch. Kyle's own pull requests and the loop's, which push from his account, are approved that way. Anyone else's still need Kyle's review.

**How it stays safe:** as in Bugger, the workflow runs on `pull_request_target`, so it always runs main's copy and checks out only main. The app's ID and key are secrets of a `kylejs-bot` environment that only main can use. Pull requests from forks, or into any branch but main, are never approved. `docs/approvals.md` lists what the repo needs for this to be safe.

**What changes:** since 2 December 2026, GitHub blocks `pull_request_target` in public repos unless an Actions event policy allows it, so the repo needs one that allows `.github/workflows/auto-approve.yml`. The cold review and the required checks still gate every merge. kylejs-bot is installed only once main requires kstack's `loop-review` check, because that check is what stops a leaked key from merging a fork's pull request, and a merge deploys.

### Defaults the loop uses unless Kyle says otherwise

- **Build and test:** `go build ./...`, `go vet ./...` and `go test -race ./...` for the service; `xcodebuild test` for the app. On the mac studio Go is not on `PATH`: it runs through `nix shell nixpkgs#go -c <command>`, such as `nix shell nixpkgs#go -c scripts/test-service`.
- **Layout and CI:** the service lives in `service/` (its `go.mod` and `Dockerfile` there) and the app in `ios/`, because CI looks for those folders and the loop can't change CI. Each CI job runs a script in `scripts/` that agents run locally too: `scripts/test-service` (already written) and `scripts/test-ios`, which the loop writes with the app, along with the app's XcodeGen or Tuist spec. `.xcode-version` pins the Xcode release on GitHub's `xcode-27` runner. A job passes with a note until its folder exists, then fails if the files it needs are missing. The image jobs wait for `service/Dockerfile`. After quick merges in a row, some `publish-image` runs on main show as cancelled, because GitHub keeps only the newest waiting run; that isn't a broken main. The loop can also change `.github/dependabot.yml`, and adds `gomod` and the app's package manager to it as they arrive.
- **Dependabot's pull requests (proposed):** kylejs-bot doesn't approve them, because Dependabot isn't an admin, and the loop can't push to their workflow changes. Kyle starts a cold review on each, then approves and merges it.
- **Merge method:** merge commits.
- **Agent guidance:** an `AGENTS.md` at the repo root, written as the first task.
- **Reviews:** the cold reviewer posts from the same GitHub account as the author.
- **When main breaks:** the loop asks before reverting.
- **Limits:** 3 tasks at once, 3 failures and 3 full reviews per task, 200 turns.
- **Screenshots:** a `loop-media` branch, showing fixture mail only, since the repo is public.
- **Real mailbox:** tests never touch it. They use fakes, as `gmail-mcp`'s do.

## Setup checklist

Every decision is made. Each step says who does it. Agent steps go through Orca's MCP from Kyle's account, and only after his yes.

### Before the first run

- [x] **Kyle:** confirm the name Pillar (chosen 11 December) and the bundle ID `dev.kylejs.pillar` (confirmed 11 December). Only a web search for other mail apps of that name was done; App Store Connect checks the name when the app's record is made.
- [x] **Kyle:** create the public repo `ky1ejs/pillar` (done 11 December).
- [x] **Agent, on Kyle's yes:** commit this doc to the repo root as `FOUNDING.md`, leaving out Kyle's email addresses. From then on this copy is the one to keep current.
- [x] **Agent, on Kyle's yes:** create the Orca workspace Pillar, slug `pillar` (done 11 December). Kyle's account owns it.
- [x] **Agent, on Kyle's yes:** create the loop's labels in it (done 11 December): `goal`, `needs-human`, `loop-read`, `follow-up`, `main-fix`, `loop-owned`, `blocked`, `size:small` and `size:large`.
- [x] **Kyle:** install Orca's GitHub app on the new repo, so pull requests link to their tasks (done 11 December).
- [x] **Agent drafts, Kyle merges:** add the CI workflows: the service's Go tests (`test-service`), the iOS build and tests on GitHub's macOS runner (`test-ios`), the image build from follow-up B (`build-image` on pull requests, `publish-image` on main), the engineering checks (`actions-pinned`, `apple-project`), and kstack's `loop-review.yml`, which the review gate has since replaced (decision 0028). Every action is pinned to a commit SHA, and Dependabot proposes bumps. The loop is blocked from writing CI files, so another agent session opened this as a pull request.
- [x] **Agent drafts, Kyle merges:** add Bugger's `auto-approve.yml` and its script, with a `test-scripts` check that runs the script's tests (follow-up D). The review gate has since replaced both, and `test-scripts` runs the gate's tests (decision 0028).
- [x] **Kyle:** apply the ruleset that kstack's `branch-rules.sh --print-ruleset` prints to the new repo's main branch, with `required_approving_review_count` set to 1 and `require_last_push_approval` set to true (follow-up D). Pass one `--check` for each of `test-scripts`, `test-service`, `test-ios`, `build-image`, `actions-pinned`, `apple-project` and `loop-review`. Apply it only once the CI workflows are on main, or every pull request waits for checks that never run. The next item changes this ruleset.
- [ ] **Kyle:** once the review gate's workflows are on main, change main's ruleset as `docs/approvals.md` lists under Requirements: require `review-gate` from the GitHub Actions app in place of `loop-review`, stop requiring branches to be up to date, and dismiss earlier approvals on a push (decision 0028). As read on 13 December 2026, the first two are done; dismissing earlier approvals on a push is still off.
- [ ] **Kyle:** set up kylejs-bot for follow-up D, as `docs/approvals.md` lists: install the app on the repo, add a `kylejs-bot` environment limited to main before adding `KYLEJS_BOT_APP_ID` and `KYLEJS_BOT_APP_PRIVATE_KEY` to it, set default workflow permissions to read-only, and leave "Allow GitHub Actions to create and approve pull requests" off. The app approves pull requests and the environment is limited to main (decision 0018, "State of the setup"); the two settings are unchecked. Remove any Actions policy that allows `pull_request_target`: the review gate doesn't use that trigger (decision 0028).
- [x] **Kyle:** install the `cold-review` plugin on the mac studio.

### Before the deploy and sign-in checks, at the end of goal 1

- [ ] Merge the homelab change for the NAS sandbox and deploy agent, and deploy it with `homelab deploy`.
- [ ] **Kyle:** after `publish-image` first pushes `pillar-service`, check its visibility in the package's settings. If it is private, make it public, so the deploy agent can pull it with no token.
- [ ] Confirm Kyle's mail domain is on Google Workspace.
- [ ] Check the consent type of the Cloud project that holds the existing OAuth client. In Testing mode, tokens expire after 7 days.
- [ ] Create the iOS OAuth client from follow-up A.
- [ ] Make the app's App Store Connect record and its internal TestFlight group.
- [ ] Give the service a tailnet-only address with a Tailscale tag and ACL.
- [ ] Give the service an Orca workspace API key for Bugger reports (follow-up C).
- [ ] Sign in from the app on your iPhone and check that your mail renders.

### Before the notifications goal

- [ ] Create an APNs key and store it in the sandbox.
- [ ] Test on a real iPhone what the simulator can't: push arrival, the extension, Focus filters and swipe feel.
