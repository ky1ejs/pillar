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
- **Sign-in codes**, from the subject alone (the service never reads a body). Matching ignores case. A subject names a sign-in code when it has either of these:
  - **A purpose phrase,** which is never vetoed: a purpose word, then a space or a hyphen, then `code`, `passcode`, `PIN`, `password` or `link` (or their plurals). The purpose words are `verification`, `verify`, `sign-in`/`signin`, `log-in`/`login`, `security`, `one-time`/`onetime`, `single-use`, `OTP`, `2FA`, `MFA`, `two-factor`/`2-factor`, `two-step`/`2-step`, `authentication`, `auth`, `authorization`/`authorisation`, `access`, `temporary`, `magic`, `activation`, `recovery`, `backup` and `password reset`; each hyphen in them may also be a space. `OTP` on its own counts too, and so does `use` or `enter` then the digits then `to sign in`, `log in`, `verify` or `confirm` (`Use 482913 to sign in to Example`). A sign-in or magic link opens the same door as a code, so it alerts under the same reason code, `sign_in_code`. Offer words never veto a purpose phrase, so `Your Example Deals verification code` alerts.
  - **A bare code,** with no purpose word but with its digits, in one of two forms: at the start of the subject or after `your`, up to two words, then `code` or `passcode`, then optionally `is`, then optionally a colon, then the digits (`Your code is 482913`, `Example code: 482913`, `Your Example account code 482913`); or the digits, `is your`, up to three words, then `code` or `passcode` (`482913 is your Example code`). The digits are 4 to 8 together, or 3 and 3 around a dash or a space (`123-456`). **Veto, bare codes only:** the bare code doesn't count when any of the words before `code` is one of these: order, purchase, product, gift, card, promo, promotion, promotional, discount, coupon, voucher, referral, reward, rewards, redemption, offer, sale; tracking, parcel, package, delivery, pickup, pick-up, collection, locker, return, returns, zip, post, postal; door, gate, entry, building, wifi, wi-fi, qr; booking, reservation, flight, hotel, trip, ticket, event, reference; invite, invitation, error. The offer veto below drops a bare code too. So `Your pickup code is 4829`, `Your Example order code is 12345678` and `Use code 4829 for 10% off` stay silent.

  That is all that counts. A `PIN` or a `password` counts only after a purpose word, so `Your gift card PIN is 1234` stays silent. A `confirmation code` names a sign-in, an order and a booking alike, so `confirmation` is neither a purpose word nor a veto word: `Your Example confirmation code: 482913` alerts as a bare code, `Your order confirmation code: 48213` is vetoed by `order`, and `Your flight confirmation code ABC123` is a booking. A lone `passcode` (`Change your passcode settings`) doesn't count.
- **Bookings**, from the subject alone. Matching ignores case. The booking nouns are `booking`, `reservation`, `appointment`, `flight`, `hotel`, `stay`, `table`, `trip`, `train`, `ticket`/`tickets`, `e-ticket`/`e-tickets`, `rental` and `itinerary`. The state words are `confirmed`, `confirmation`, `changed`, `cancelled`/`canceled`, `delayed`, `rescheduled`, `reminder`, `reference`, `change:` then a word, and `number` then the number (`Booking number: AB12`; `Reservation number lookup` doesn't count). A subject names a booking when it has any of these, unless the offer veto below drops it:
  - a booking noun, optionally a reference with a digit in it (`EX123`, `#4829`), then up to two of `is`, `are`, `was`, `were`, `has`, `have`, `been` or `now`, an optional colon, then a state word (`Booking confirmed: London to Leeds`, `Flight EX123 is delayed`, `Flight change: EX123 now departs at 9:40`);
  - `your`, up to two words, a booking noun, up to four words, then a state word (`Your reservation at Example Bistro is confirmed`, `Your car rental is confirmed`, `Your appointment has changed`);
  - `confirmed`, `confirmation` or `reminder` (then a colon, `of` or `for`, optionally) then `your` and a booking noun (`Confirmed: your table for two`, `Reminder: your appointment on Friday`);
  - `your upcoming` and a booking noun (`Your upcoming trip to Lisbon`);
  - `your` train, rail, flight or event `ticket(s)`; `e-ticket(s)` anywhere; `boarding pass`;
  - `itinerary for`, `itinerary is ready`, `itinerary update`, or a trip, travel or flight `itinerary`;
  - `check in` or `check-in`, optionally `now`, then `for your` and a booking noun (`Check in now for your flight to Paris`); `check-in is open`; `online check-in`.

  A booking noun with no state word doesn't count, so a bare `your ticket` (`Your ticket to summer savings`, `Your support ticket has been updated`), `Train strike dates confirmed` (the noun and `confirmed` are not next to each other and there's no `your`) and `Complete your booking and save` stay silent. `change` needs the colon and the singular, so `Booking changes: free on every fare` stays silent.
- **Offer veto, bookings and bare codes:** a booking or bare-code subject that also has any of these is neither: `N% off`; `£N off` (or `$`, `€`); `save` then a number, optionally `up to` or a currency sign (`save 10%`, `save £20`); `and save` or `to save`; `from £N` (or `$`, `€`); a word that starts with `discount`, `coupon`, `promo` or `voucher`, so `discounted`, `promotion` and `vouchers` veto too; the whole word `deal`, `deals`, `offer`, `offers`, `sale` or `sales`; `for less`; or `add a` then `car`, `hotel`, `room` or `flight`. Only `add a hotel` and the like veto: `hotel`, `room` and `flight` alone don't, so `Your hotel booking confirmation` alerts. `save time` and `Save the date` are no offer. The veto never applies to a purpose phrase, so `Your Example Deals verification code` alerts.
- **What the patterns still get wrong.** They lean toward alerting, because a missed sign-in code is the worse error: where a plain pattern can't tell two kinds apart, both alert, and the veto lists cover only forms that name no purpose. Each family below has known-misjudgement rows in `TestSubjectCorpus`, pinned at today's answer; a row moves to the main corpus when a pattern fixes it.
  - *Alerts that should stay silent:*
    - a code for a thing or service that a purpose word names (`Your door access code: 4829`, `Your early access code`), since purpose phrases are never vetoed;
    - a bare code for a thing whose name is not on the veto list (`Your wristband code is 4829`);
    - a promotion or a news item that puts a booking noun next to a state word, or after `your`, with no offer word (`Your booking is confirmed - ask about our spa`, `Flight change: fees waived this summer`, `Support ticket confirmed: we're on it`);
    - a ticket sale that names the kind of ticket with no offer word (`Get your train tickets before they sell out`).
  - *Real mail that stays silent:*
    - a code with neither a purpose word nor its digits (`Your Example code`), including one named with a purpose word the list lacks (`Your Example sign-on code`);
    - a code not called a code, passcode, PIN, password or link (`Example verification: 482913`, `Confirm your sign-in request: 482913`);
    - a PIN or password with no purpose word (`Your Example PIN is 4829`, `Your Example password is 48291357`);
    - a bare code from a brand named after a veto or offer word (`Your Example Rewards code is 482913`, `Your Example Deals code is 482913`), or with more than two words before `code` (`Your new Example account code is 482913`);
    - a sign-in prompt with no code at all (`Sign in to Example`);
    - a booking from a brand named after an offer word (`Your Example Deals booking is confirmed`), or one that quotes an offer (`Booking confirmed - save 10% next time`, `Your booking is confirmed - sale ends Friday`);
    - a booking that names no booking noun with a state word (`You're going to Leeds!`, `Your tickets for Example Fest`, `Your Example Airlines confirmation code is ABC123`).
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
