# Mail service

`service/` is Pillar's mail service, a Go module (`github.com/ky1ejs/pillar/service`) that runs in Docker on the NAS. It will decide notifications and run snooze (FOUNDING.md). This page lists its settings, its endpoints and where it may connect. Each change to the service that adds a setting, an endpoint or an outbound host documents it here.

## Build and test

- `nix shell nixpkgs#go -c scripts/test-service` builds, vets and runs `go test -race ./...`. CI's `test-service` job runs the same script, with the Go release that `service/go.mod`'s `toolchain` line names.
- `docker build service` builds the image: a static binary on `gcr.io/distroless/static-debian13:nonroot`, with no shell, run as the non-root user `nonroot`. Pass `--build-arg VERSION=<version>` to set the version `/healthz` reports; it is `dev` otherwise.
- Base images are pinned by digest. Dependabot proposes bumps for them and for Go modules each week.
- Standard library only, plus `modernc.org/sqlite` (a pure-Go SQLite driver, so the image builds with CGO disabled). Any other dependency needs Kyle's yes (FOUNDING.md, "Asks Kyle first").

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_LISTEN_ADDR` | `:8080` | The `host:port` the HTTP server listens on. |
| `PILLAR_LOG_LEVEL` | `info` | The lowest level logged: `debug`, `info`, `warn` or `error`. |
| `PILLAR_SHUTDOWN_TIMEOUT` | `10s` | How long in-flight requests get to finish after SIGTERM, as a Go duration. |
| `PILLAR_DB_PATH` | `/data/pillar.db` | The SQLite database file. The image declares `/data` a volume; mount one there to keep the database. |
| `PILLAR_POLL_INTERVAL` | `30s` | How often the change feed polls Gmail, as a Go duration of at least `1s`. |
| `PILLAR_FEED_MAX_ATTEMPTS` | `5` | How many non-retryable failures one message gets before the change feed skips it, a whole number of at least 1. |
| `PILLAR_VIP_FILE` | `/data/vip.md` | The VIP list for the [notification rules](#notification-rules), in Keep.md's format. A missing file is an empty list. |
| `PILLAR_DIGEST_LABEL` | `Digest` | The name of the Gmail label whose mail the notification rules ignore (D6). |

A value that doesn't parse stops the service at start with an error naming the variable. Sign-in's variables are under [Sign-in](#sign-in).

## Logs

The service writes one JSON object per line to standard output, through `log/slog`. Logs never carry mail content: no sender, recipient, subject, snippet or body. Log message ids and counts only.

## Database

One SQLite file at `PILLAR_DB_PATH` (`service/internal/store`). The service applies any migrations the file lacks when it starts, and refuses to start on a file a newer build has migrated. A feature adds its tables by appending a migration; shipped migrations never change. Tables so far:

- `kv`: key-value settings. `gmail.history_id` is the last Gmail history id the change feed fully handled.
- `feed_emitted`: message ids the change feed has handed on in the past 7 days, so none is handed on twice.
- `feed_failures`: how many times each message has failed non-retryably, so the count survives a restart.
- `feed_skipped`: messages the change feed gave up on, with their id, a reason code (`handler_error` or `metadata_error`) and the time. Both tables are pruned after 7 days.
- `muted_senders`: senders muted with "less like this" (FR-8), by lower-cased address.
- `sent_to`: whether the account has sent mail to an address, and when that was last asked of Gmail (DR rule 2).

## Change feed

`service/internal/feed` polls Gmail every `PILLAR_POLL_INTERVAL`:

1. With no stored history id, it stores the mailbox's current one and hands on nothing, so a first start never replays old mail.
2. Otherwise it pages through `history.list` (message additions only) from the stored id.
3. For each message added with the `INBOX` label, and not handed on before, it reads the message's metadata (`From`, `To`, `Cc`, `Subject`, `Date`, `List-Id` and the label ids; never a body) and, if it is still in the inbox, hands it on.
4. Only after every message is handled does it store the new history id. A failed handler stops the poll; the next one offers that message again.

A 404 from `history.list` means the stored id is older than Gmail keeps: the feed stores the current id and hands on nothing from the gap. A network error, a 429, a 5xx, a 401 that a fresh token did not cure, a rate-limit 403, or a failure to get an access token that is not a sign-out (Google's token endpoint answering 5xx or unreachable, or refusing the client) waits 5 seconds, doubling to at most 5 minutes, before the next try, and logs one warning per try. While signed out (sign-in off, or no usable token) each poll gets `token.ErrSignedOut`; the feed makes no request and waits for the next interval or, when sign-in is on, for a sign-in to store a token (`auth.Session.Wait`), whichever comes first.

A message that keeps failing does not block later mail. A handler error (unless the handler marks it `feed.Transient`, as a passing failure of something it depends on rather than of the message), or a `messages.get` answer that is a 4xx other than 404 and not retryable (a 400 or a plain 403, say), counts one failed attempt for that message. At `PILLAR_FEED_MAX_ATTEMPTS` (default 5) failed attempts the feed records the message in `feed_skipped`, logs one error line with its id, the reason code and the attempt count (nothing from the message), never hands it on, and carries on with later messages and the history id. Until then each failure stops the poll as before. Retryable errors (the list above), sign-out, a cancelled context and any other failure that is not an answer from Gmail (a response cut off mid-body, a token error) never count, and a 401 is one of the retryable errors. A skipped message is not offered again, even after a restart.

The Gmail client (`service/internal/gmail`) takes its access token from a `token.Source` (`service/internal/token`), and makes only these calls, all within `gmail.modify`: `users.getProfile`, `history.list`, `messages.get` with `format=metadata`, `messages.list` with a search query (ids only), `threads.get` with `format=minimal` and a `fields` mask of message ids and label ids (so no snippet), `messages.modify`, `threads.modify`, `labels.list` and `labels.create`. Tests run it against the fake Gmail in `service/internal/gmail/gmailtest`.

## Notification rules

`service/internal/rules` decides, for each message the change feed hands on, whether it notifies: `silent`, `normal`, or `time_sensitive` (FOUNDING.md, FR-1 to FR-4, FR-8, D6, D7). It logs one `notification decision` line per message with the message id, the level (`notify`) and a reason code, and nothing else. Nothing is pushed yet.

The rules run in this order, and the first that matches decides:

| # | Rule | Level | Reason code | Why |
|---|---|---|---|---|
| 1 | The sender is muted | silent | `muted` | FR-8: nothing overrides "less like this". |
| 2 | The message carries the digest label (`PILLAR_DIGEST_LABEL`) | silent | `digest` | D6: the digest labeller's mail is ignored. |
| 3 | The message carries `SENT` | silent | `own_mail` | Mail the account sent itself, such as a note to self. |
| 4 | The sender is on the VIP list | time-sensitive | `vip` | DR rule 1, FR-2. |
| 5 | Another message in its thread carries `SENT` | time-sensitive | `thread_reply` | DR rule 1, FR-2: a reply in a thread the account wrote in. |
| 6 | The account has sent mail to the sender | normal | `wrote_to` | DR rule 2, FR-3. |
| 7 | The subject names a sign-in code | normal | `sign_in_code` | DR rule 3's exception, FR-4. |
| 8 | The subject names a booking | normal | `booking` | DR rule 3's exception, FR-4. |
| 9 | Promotions, Social, Forums or Updates | silent | `bulk_category` | DR rule 3, FR-4. |
| 10 | A no-reply sender | silent | `no_reply` | DR rule 3, FR-4. |
| 11 | Anything else | silent | `no_rule` | FR-1: only mail a rule passes notifies. |

Gmail's `IMPORTANT` label counts for nothing (D7). Rules 1 to 3 come first so that a muted, digest or own message is silent whoever sent it. Rules 4 to 6 come before the bulk rules (9 and 10), so a VIP or a known sender is heard even from a bulk category. The exceptions (7 and 8) apply to any mail that reaches them, not only bulk mail.

- **Sender:** the address in `From` as Go's `net/mail` parses it, lower-cased. A `From` with no address matches no sender rule. Mute, the VIP list and the `sent_to` cache take any address, such as `pat.o'brien@example.com`; only the search below asks for a plain address (letters, digits and `._%+=-` before one `@` and a dotted domain).
- **VIP list:** a file at `PILLAR_VIP_FILE` in the format of homelab's Keep.md (D8). Only Markdown list items count (`- `, `* ` or `+ `), each one bare address (as `net/mail` reads it, so an apostrophe is fine) or one `@domain`, which covers the domain's subdomains too; other lines are prose. Items that are neither are counted in a warning. Each message checks the file's size and modification time and reads it again when either changed, so an edit takes effect without a restart. A missing file is an empty list, logged once until it appears; a file over 64 KiB or not a plain file is an empty list too, logged once per change.
- **Thread reply:** one `threads.get` for the message's thread, asking for message ids and label ids only. A message whose id is its thread's id started the thread, so nothing the account sent comes before it and Gmail isn't asked.
- **Has written to:** one search, `in:sent {to:A cc:A bcc:A}` with at most one result, as homelab's gmail-mcp labeller asks it, for a plain address only; any other address, which could change the query, counts as not written to. The answer is cached in `sent_to`: a yes for 30 days, a no for one day, since a first reply turns it.
- **Sign-in codes**, from the subject alone (the service never reads a body). Any one of these, unless the veto below drops it:
  - a code, passcode or PIN named with what it is for: `verification`, `security`, `sign-in`, `log-in`/`login`, `one-time`, `access`, `confirmation`, `authentication`, `2FA` or `two-factor`, then `code`, `passcode` or `pin`;
  - a sign-in, log-in or magic link (`Your Example sign-in link`): a link opens the same door as a code, so it alerts under the same reason code, `sign_in_code`;
  - `one-time password` or `OTP`;
  - `use` or `enter` the digits `to sign in`, `log in`, `verify` or `confirm` (`Use 482913 to sign in to Example`);
  - the digits then `is your`, any words, `code` or `passcode` (`482913 is your Example login code`);
  - `your`, up to two words, `code`, `passcode` or `pin`, then `is` or a colon and the digits (`Your code is 482913`, `Your Example account code: 482913`, `Your Example PIN is 4829`).

  The digits are 4 to 8 together, or 3 and 3 around a dash or a space (`123-456`). **Veto:** a code for something else is dropped when its name comes straight after `your`: `order`, `purchase`, `order`/`purchase`/`flight`/`booking`/`reservation`/`hotel`/`trip` `confirmation`, `tracking`, `gift` or `gift card`, `zip`, `post`/`postal`, `promo`/`promotion`/`promotional`, `discount`, `coupon`, `voucher`, `referral`, `parcel`, `delivery`, `reward` or `invite`, then `code` or `passcode`. Offer words do not veto a sign-in code, so `Your Example Deals verification code` alerts. A lone `passcode`, and `your code` with digits but no `is` or colon, don't count.
- **Bookings**, from the subject alone. Any one of these, unless the offer veto below drops it:
  - `booking`, `reservation`, `appointment`, `flight`, `hotel`, `trip` or `train`, then `confirmed`, `confirmation`, `reference` or `number` (`Your flight confirmation code ABC123` is a booking, not a sign-in code);
  - `booking`, `reservation`, `appointment`, `flight`, `hotel`, `table`, `trip`, `stay`, `train`, `ticket` or `tickets`, then up to four words, then `confirmed` (`Your reservation at Example Bistro is confirmed`, `Your tickets for Example Fest are confirmed`);
  - `confirmed` or `confirmation` (`of` or `for`) `your` booking, reservation, appointment, stay, flight, table or trip;
  - `your` train, rail, flight or event tickets; `e-ticket`; `boarding pass`. A bare `your ticket` does not count: ticket sales and support tickets stay silent;
  - `itinerary for`, `itinerary is ready`, `itinerary update`, or a trip, travel or flight `itinerary`;
  - an itinerary, flight, booking or reservation that `has changed`, or `change`/`changes` then a colon and a word (`Flight change: EX123 now departs at 9:40`). `Flight changes made easy` does not count.

  A lone word such as "booking" doesn't count, so "Complete your booking and save" stays silent.
- **Offer veto, bookings only:** a booking subject that also says `N% off`, `£N off` (or `$`, `€`), `save N` or `save up to N` (with or without a currency sign), `discount`, `coupon`, `promo`, `voucher`, `for less`, `add a car`, `hotel`, `room` or `flight`, or the word `deal`/`deals` or `offer`/`offers`, is no booking, so "Your trip is confirmed - add a car for less" and "Hotel deals confirmed for summer" stay silent. `save time` and `Save the date` are not offer phrases. The veto does not apply to sign-in codes.
- **What the patterns still get wrong.** The patterns lean toward alerting: a missed sign-in code is the worse error, so where a plain pattern could not tell two subjects apart it lets both through. `TestSubjectCorpus` has a row for each item here, in its known misjudgements, pinned at today's answer. A subject on this list moves to the main corpus when a pattern fixes it.
  - *Alerts that should stay silent:* a promotion that uses a booking phrase with no veto word (`Your booking is confirmed - ask about our spa`); a promotion that borrows `flight change:` (`Flight change: fees waived this summer`); a ticket sale that names the kind of ticket (`Get your train tickets before they sell out`); and a code for something else with a word between `your` and its name (`Your Example order code is 12345678`), because the veto reads only the word right after `your`, so that a brand called Rewards or Delivery does not hide its sign-in codes.
  - *Real mail that stays silent:* a code with no `your` (`Example code: 482913`); a sign-in prompt with no code phrase (`Sign in to Example`); a booking from a brand named after an offer word (`Your Example Deals booking is confirmed`); a real booking that quotes an offer (`Booking confirmed - save 10% next time`); tickets with no word that says they are confirmed (`Your tickets for Example Fest`); and a booking worded without a booking phrase (`You're going to Leeds!`).
- **No-reply senders:** the address's local part, or one of its `-`, `_`, `.` or `+` separated parts, is `noreply`, `no-reply`, `no_reply`, `no.reply`, `donotreply` or `do-not-reply` (with any of those separators).
- **Digest label:** matched by name, without regard to case, among the mailbox's user labels. Its id is looked up at most once an hour, so a label made or renamed takes effect within the hour. The rule sees only a label already on the message when the feed first reads it; the digest labeller runs on a timer, so it often hasn't labelled new mail yet, and this is tracked as an open question (D6).
- **Muting:** `Rules.MuteSender` adds a sender to `muted_senders`. Its HTTP endpoint comes with the APNs work.

A Gmail or store error leaves the message with the change feed, which offers it again on the next poll. Only Gmail refusing with a 400 the thread or search this message asked for counts toward `PILLAR_FEED_MAX_ATTEMPTS`; a 401 or 403 is about the account's access, not the message. A store error, a failed label lookup and a Gmail error that is no answer (a network or token error) are marked `feed.Transient`; a retryable error or a sign-out stays one through the wrapping, so the feed backs off as usual.

## Shutdown

On SIGTERM or SIGINT the service stops accepting connections, gives in-flight requests up to `PILLAR_SHUTDOWN_TIMEOUT` to finish, logs `stopped` and exits 0. A second signal during that wait kills it at once.

## Sign-in

Kyle signs in once, in the app (FOUNDING.md, follow-up A). Google Sign-In gives the app a one-time server auth code for the web client, the app posts it to `POST /v1/auth/code`, and the service exchanges it for its own refresh token. The code lives in `service/internal/auth`. Every call it makes to Google (token exchange, refresh, userinfo, revoke) goes through `egress.NewClient()`.

### Variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_GOOGLE_CLIENT_ID` | none | The Google **web** client's ID. The app's server code is issued to this client. |
| `PILLAR_GOOGLE_CLIENT_SECRET` | none | The web client's secret. |
| `PILLAR_TOKEN_KEY` | none | The 32-byte key the refresh token is sealed under, as base64 or 64 hex digits: `openssl rand -base64 32`. Keep it apart from the data volume. |
| `PILLAR_GOOGLE_ACCOUNT` | none | The only Google account allowed to sign in. Unset, any verified account that reaches the service can, and the service logs a warning at start. Set it in the deployment, never in this repo. |
| `PILLAR_TOKEN_FILE` | `/data/google-token.json` | Where the sealed refresh token lives: on the data volume. |

The first three come as a set. With none of them set, sign-in is off: `GET /v1/auth/status` reports `configured: false` and `POST /v1/auth/code` answers 503. With only some set, the service refuses to start. Secrets print as `[redacted]` if a config value is ever logged.

### The sealed token (NFR-10)

The refresh token is sealed with AES-256-GCM under `PILLAR_TOKEN_KEY`, with the account bound in as additional authenticated data, so editing the file's account field makes it unreadable. It is written to a temporary file with mode 0600 in a 0700 folder and renamed over the old one, so a crash leaves the old token whole. The scopes Google granted sit beside it in plain text; they grant nothing. A file that a wrong key, an edit or another account's binding makes unreadable counts as signed out.

### Checks before anything is stored

`POST /v1/auth/code` stores the refresh token only when all of these pass:

- **Scopes (NFR-11):** the grant holds `https://www.googleapis.com/auth/gmail.modify` and nothing but it and the identity scopes sign-in asks for (`openid`, `email`, `profile`, and their `userinfo.email` and `userinfo.profile` URL forms). `https://mail.google.com/`, any `gmail.settings.*` scope, or any other scope Google adds from an earlier grant is refused.
- **Account:** Google's userinfo endpoint reports a verified address, and it is `PILLAR_GOOGLE_ACCOUNT` when that is set.
- **Refresh token:** Google returned one.

A grant refused for its scopes or account is revoked at Google's revoke endpoint, since Google has issued it and nobody would hold it. Revoking can end the whole grant for the web client, including a token already stored for the same account; the token source then finds it dead and reports signed out. A grant with no refresh token is not revoked, so a token already stored keeps working. Nor is one whose sign-in fails for a passing reason (userinfo unreachable, the token file unwritable) while a working token is stored; with nothing stored, it is revoked, since nobody would hold it.

### Assumptions to check against a real sign-in

These come from Google's guide to server-side access for mobile sign-in, not from a sign-in against the real client yet:

- The exchange is a form post to `https://oauth2.googleapis.com/token` with `grant_type=authorization_code`, the code, the web client's ID and secret, and `redirect_uri` present and empty, since no web redirect is behind a code from the iOS SDK. No PKCE verifier is sent: the app's SDK keeps its own.
- Google returns a refresh token on each exchange of a server code. If it doesn't on a repeat sign-in, the endpoint answers `no_refresh_token`, and removing the app's access in the Google account and signing in again gets one.

### The token source

`auth.Session` is the `token.Source` the Gmail client and the change feed take; with sign-in off they get `token.None`. `AccessToken(ctx)` returns an access token, refreshing it two minutes before it expires. It returns an error wrapping `token.ErrSignedOut` (which `auth.ErrSignedOut` is) when no token is stored, the stored one can't be read, or Google answers `invalid_grant`. After `invalid_grant` it sends that refresh token to Google no more, so a signed-out service makes no requests to Google. `Wait(ctx)` returns when a sign-in stores a new token, for work that would rather block than poll; the change feed uses it to wake at once after a sign-in. `Invalidate()` drops a cached access token Gmail refused. The Gmail client finds it on its `token.Source` with a type assertion (`token.Invalidator`, so `gmail` never imports `auth`): on a 401 it calls `Invalidate()` and sends the request once more with a fresh token, so a request is sent at most twice. If the resend is a 401 too, the call fails with that 401, which counts as retryable: the feed backs off and logs one warning per step, and the 401 never counts toward a message's skip limit. A 401 never signs the service out and never touches the stored grant. The service is signed out only when Google's token endpoint answers `invalid_grant` to a refresh, which is what happens after the user removes the app's access in their Google account: the next refresh fails, `/v1/auth/status` says `signed_in: false`, and the service stays signed out until the next sign-in. (The in-memory mark of the refused token is lost on a restart, which then tries the stored grant once more.) One refresh reaches Google at a time; `SignedIn`, `Wait` and `Invalidate` never wait on one in flight.

### Logs

Sign-in logs its outcome and, for a refused scope, the scope's name. It never logs a code, a token, the client secret or the account's address, and its errors carry Google's status and error code only. A test runs sign-in, replay, refresh and refusals and fails if the logs hold any of these.

## Endpoints

### `GET /healthz`

Answers 200 with:

```json
{"status": "ok", "version": "dev", "uptime_seconds": 42}
```

- `version`: the `VERSION` build argument the image was built with. CI passes none yet, so images it publishes report `dev`.
- `uptime_seconds`: whole seconds since the process started.

Any other method gets 405. It needs no authentication and reveals nothing about mail.

### `GET /v1/auth/status`

Answers 200 with whether sign-in is configured and whether a readable token is stored that Google hasn't refused. It holds no token or address, and asks Google nothing.

```json
{"configured": true, "signed_in": false}
```

### `POST /v1/auth/code`

Takes the one-time server auth code the app got from Google Sign-In, as JSON:

```json
{"code": "<server auth code>"}
```

On success it answers 200 with the same body as `/v1/auth/status`. Refusals answer `{"error": "<reason>"}`:

| Status | `error` | Why |
|---|---|---|
| 400 | `bad_request`, `bad_code` | Not one JSON object with only a `code`, or a code that is empty, over 1,024 characters, or not printable ASCII. |
| 400 | `code_rejected` | Google refused the code: expired, already used, or for another client. |
| 403 | `scope_refused` | The grant is wider than `gmail.modify` and the identity scopes, or lacks `gmail.modify`. Nothing stored; grant revoked. |
| 403 | `account_refused` | Another account, or an unverified one. Nothing stored; grant revoked. |
| 409 | `code_already_used` | This code was presented within the last hour. Google isn't asked again. |
| 413 | `body_too_large` | The body is over 4 KiB. |
| 415 | `json_required` | The `Content-Type` isn't `application/json`. |
| 429 | `too_many_attempts` | 64 codes arrived within an hour. |
| 502 | `no_refresh_token`, `sign_in_failed` | Google returned no refresh token, or couldn't be reached or answered an error. |
| 503 | `not_configured` | Sign-in's variables are unset. |

Sign-ins run one at a time, and each code is remembered by its SHA-256 for an hour, so a replayed or concurrent copy never reaches Google. Once Google has been asked, the exchange finishes even if the app disconnects.

**No authentication.** Like every endpoint in this goal, both have no auth of their own: the service is reachable only over the tailnet (FOUNDING.md, D15), and that is the boundary. Anyone on the tailnet can post a code. What limits that is `PILLAR_GOOGLE_ACCOUNT`: a code for another account is refused and its grant revoked, so set it in every deployment. Requiring `application/json` keeps a web page in a tailnet browser from posting a code cross-site, since that needs a CORS preflight the service never answers.

## Egress allow list

Every outbound HTTP client in the service comes from `egress.NewClient()` in `service/internal/egress`. Its transport refuses, before any connection opens, a request that isn't `https` or whose host isn't one of these exactly:

| Host | Why |
|---|---|
| `oauth2.googleapis.com` | Google token exchange and refresh. |
| `openidconnect.googleapis.com` | Checking which Google account signed in. |
| `gmail.googleapis.com` | The Gmail API. |
| `api.push.apple.com` | APNs, production. |
| `api.sandbox.push.apple.com` | APNs, development builds. |
| `orca-api.fly.dev` | Orca's task-intake API, for Bugger reports. |

The client also:

- refuses every redirect, so a listed host can't send it somewhere else;
- ignores `HTTPS_PROXY` and the other proxy variables, since a proxy would see every destination;
- times out each request after 30 seconds.

A test parses every other non-test file in `service/` and fails if one makes its own `http.Client` or `http.Transport` value (a literal, `new`, or a non-pointer variable or field), uses `http.DefaultClient`, `http.Get` and the like, dials or opens a packet socket with `net` or `crypto/tls`, under any import name, or imports a package that dials for itself (`net/smtp`, `net/rpc`, `net/rpc/jsonrpc`, `log/syslog`, `net/http/httputil`). It checks names, not types, so it is a tripwire rather than proof. Changing the list needs Kyle's approval (FOUNDING.md, "Asks Kyle first"); update this table and the test in `egress_test.go` with it.
