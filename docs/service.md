# Mail service

`service/` is Pillar's mail service, a Go module (`github.com/ky1ejs/pillar/service`) that runs in Docker on the NAS. It decides notifications and pushes them, runs snooze, and takes Bugger reports from the app and files them in Orca (FOUNDING.md). This page lists its settings, its endpoints and where it may connect. Each change to the service that adds a setting, an endpoint or an outbound host documents it here.

## Build and test

- `nix shell nixpkgs#go -c scripts/test-service` checks that the code generated from `api/openapi.yaml` is current and tests the document ([Endpoints](#endpoints)), then builds, vets and runs `go test -race ./...`. CI's `test-service` job runs the same script, with the Go release that `service/go.mod`'s `toolchain` line names.
- `docker build service` builds the image: a static binary on `gcr.io/distroless/static-debian13:nonroot`, with no shell, run as the non-root user `nonroot`. Pass `--build-arg VERSION=<version>` to set the version `/healthz` reports; it is `dev` otherwise.
- Base images are pinned by digest. Dependabot proposes bumps for them and for Go modules each week.
- Standard library only, plus `modernc.org/sqlite` (a pure-Go SQLite driver, so the image builds with CGO disabled) and `github.com/oapi-codegen/runtime`, which the generated routes use to bind path and query parameters. The code generator, oapi-codegen, is a build-time tool in its own module, `api/go.mod`, and isn't linked in (decision 0036). Any other dependency needs Kyle's yes (FOUNDING.md, "Asks Kyle first").

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_LISTEN_ADDR` | `:8080` | The `host:port` the HTTP server listens on. The port is a number from 0 to 65535. |
| `PILLAR_LOG_LEVEL` | `info` | The lowest level logged: `debug`, `info`, `warn` or `error`. |
| `PILLAR_SHUTDOWN_TIMEOUT` | `10s` | How long in-flight requests get to finish after SIGTERM, as a Go duration. |
| `PILLAR_DB_PATH` | `/data/pillar.db` | The SQLite database file. The image declares `/data` a volume; mount one there to keep the database. |
| `PILLAR_POLL_INTERVAL` | `30s` | How often the change feed polls Gmail, as a Go duration of at least `1s`. |
| `PILLAR_FEED_MAX_ATTEMPTS` | `5` | How many non-retryable failures one message gets before the change feed skips it, a whole number of at least 1. |
| `PILLAR_VIP_FILE` | `/data/vip.md` | The VIP list for the [notification rules](#notification-rules), in Keep.md's format. A missing file is an empty list. |
| `PILLAR_DIGEST_LABEL` | `Digest` | The name of the Gmail label whose mail the notification rules keep silent when it is already on a message (D6, decision 0045). |

A value that doesn't parse stops the service at start with an error naming the variable. Sign-in's variables are under [Sign-in](#sign-in), the APNs key's under [Pushes](#pushes), and the reports folder and Orca key under [Bug reports](#bug-reports).

## Checking the config

`pillar-service check-config` runs the checks the service runs on its settings at start, then exits. It reads the same environment variables and loads the APNs key file they name, through the same code as the service, so it passes exactly the settings the service would start with. It opens no connection, listens on no port and opens nothing on the data volume: no database, token or reports folder.

- **Exit 0:** the service would start. It prints one line saying which of sign-in, pushes and Orca intake are on, such as `config ok: sign-in on, pushes on, Orca intake off`.
- **Exit 1:** the service would refuse to start. It prints the error the service would stop with, prefixed `pillar-service:`, on standard error.
- **Exit 2:** an argument it doesn't know. With no argument, `pillar-service` runs the service.

Neither output holds a secret or the key. The OK line holds no value at all. An error names the variable; for a setting that isn't secret, such as `PILLAR_LISTEN_ADDR` or `PILLAR_LOG_LEVEL`, it also quotes the value it refused. Errors about the client secret, the token key, the Orca key and the APNs key file quote nothing: not the key, and not the file's path, since a key pasted in place of its path would otherwise be printed as the path.

The image is distroless, so run it as the image's entrypoint, with the service's environment and the key's folder mounted as the service has them, for example `docker run --rm --network none -e PILLAR_APNS_KEY_FILE ... -v <keys>:/apns:ro <image> check-config`. Images that have the command carry the label `dev.kylejs.pillar.check-config=1`. Check for it first: an older binary ignores the argument and starts the service.

It runs the checks start makes before it opens anything, and no more. It checks `PILLAR_LISTEN_ADDR`'s port but doesn't look up its host, which only listening does. A VIP file is read at each message, not at start, so a bad one isn't caught here, and the database, the sealed token and the reports folder are checked when the service opens them.

## Logs

The service writes one JSON object per line to standard output, through `log/slog`. Logs never carry mail content: no sender, recipient, subject, snippet or body. Log message ids and counts only.

## Database

One SQLite file at `PILLAR_DB_PATH` (`service/internal/store`). The service applies any migrations the file lacks when it starts, and refuses to start on a file a newer build has migrated. A feature adds its tables by appending a migration; shipped migrations never change. Tables so far:

- `kv`: key-value settings. `gmail.history_id` is the last Gmail history id the change feed fully handled. `feed.passed_at` is when, in Unix seconds, the last poll the feed finished began (or it last restarted at the current history id): every message that arrived before then has been handled, skipped or left behind, and the feed never offers it again. `feed.passed_seq` is that poll's number in the store's event order, `store.seq` (see `push_deliveries` below).
- `feed_emitted`: message ids the change feed has handed on in the past 7 days, so none is handed on twice.
- `feed_failures`: how many times each message has failed non-retryably, so the count survives a restart.
- `feed_skipped`: messages the change feed gave up on, with their id, a reason code (`handler_error` or `metadata_error`) and the time. Both tables are pruned after 7 days.
- `muted_senders`: senders muted with "less like this" (FR-8), by lower-cased address.
- `sent_to`: whether the account has sent mail to an address, and when that was last asked of Gmail (DR rule 2).
- `devices`: registered APNs device tokens, one row per token, with the app's id for the install, the environment (`sandbox` or `production`), the device's current run of refusals for reasons the service doesn't know, and whether that run disabled it.
- `push_deliveries`: each push claimed for a device, by message id, device id and kind (`alert` for a message's arrival alert, whoever sends it; `sync`; or `snooze:<return time in Unix seconds>` for a [snooze's return](#snooze) reminding of a message that already arrived), with its state (`claimed`, `sent`, `failed` or `unconfirmed`; see [Delivery](#delivery-at-most-once-per-message-and-device)), the time it was claimed, and its number in the event order. A retried message never pushes twice to one device.
- `notified`: each message that alerted, with its level, reason code and time (FR-9). Pruned after 7 days.

  A `push_deliveries` row is pruned once it is over 7 days old and nothing will try that push again, and not before. Two things try a push again, each with no limit on time: the change feed, which retries a passing failure until it finishes the message, even across a restart; and a [snooze](#snooze) return in state `returned`, which retries its alert. So a row goes once all three hold:

  1. it was claimed over 7 days ago, by the clock;
  2. the feed has finished a poll begun after the claim. A message the feed claimed for and has not finished keeps the stored history id from moving past it, so no poll that began after the claim can finish until the feed has finished the message. "After" is read two ways, and both must hold: the poll's number in the event order is above the claim's, and the poll began in a later second than the claim (`feed.passed_at`). Until the feed has finished a poll at all, no row goes;
  3. its message has no snooze in state `returned` whose move to `returned` comes at or before the claim in the event order.

  The event order is a counter in `kv`, `store.seq`. It rises by one as the feed begins each poll and as the snooze scheduler moves a snooze on to its next state. A claim records it as it stands. So a claim made after a poll began or a snooze moved on has at least that number, and one made before has less, whatever the clock read.

  This holds however the feed stops working on a message: it handles it, skips it at `PILLAR_FEED_MAX_ATTEMPTS`, finds it gone (404) or out of the inbox, or leaves it behind when Gmail's history id has expired and the feed restarts at the current one. The prune runs each time the notifier handles a message and before each snooze return's alert, in one transaction with the `notified` prune. While the feed is stuck retrying one message, no row claimed after its last finished poll began is pruned; those rows go once it moves on, as they then meet the rule.

  For claims, polls and snooze moves made under this version, a claim the feed or a snooze return may still retry is kept whichever way the wall clock is set, for as long as it retries: the event order in conditions 2 and 3 keeps it, whatever the clock reads. For those rows, the clock decides only when a row that nothing will try again goes:

  - Clock set back. A row claimed before the step reads as younger than it is, so it goes up to the size of the step late: it waits to read as over 7 days old, and for a poll that began in a later second than it. A row claimed after the step goes as on a steady clock.
  - Clock set forward. Every row claimed before the step reads as older than it is, so one the feed has passed, and no return holds, can go up to the size of the step early. Nothing will try that push again, so none is sent twice.

  A database upgraded from before the event order (migration 7) gives each row it holds a number on the clock's scale: a claim's is the second it was claimed, a snooze's the second it last changed. `store.seq` starts at the highest of those and `feed.passed_at`, so every later poll and move takes a number above them all, and every later claim one at least as high. A `feed.passed_at` no later than the clock at the upgrade also becomes `feed.passed_seq`, so the first prune treats rows from before as main would; one ahead of the clock leaves `feed.passed_seq` unset, so no row goes until the feed finishes a poll begun after the upgrade.

  Because rows written before the upgrade carry clock readings as their numbers, the sentences above about a wall clock set back or forward hold only for rows made under this version. Databases upgraded from before migration 7 with a wrong clock in their history are not supported ([decision 0030](decisions/0030-upgraded-databases-with-a-wrong-clock-unsupported.md): the unsupported case is a database that held version-6 rows, with a wrong clock in its history, when it was upgraded; an empty one is supported. The one deployed instance's database may predate migration 7, but the owner says it holds no data, and nobody has signed in to it. Before the first real sign-in, check whether it held such rows; if so, the owner resets it, and the record tracks that). Claims and returns from before the upgrade can behave as they did on main: a claim still being retried can be pruned at 7 days and alert a device again, or a passed arrival alert can silence a return. That lasts until the feed has finished its first poll under this version and each snooze that was `returned` at the upgrade has left `returned`. Three such states are pinned by tests, and the list is not complete: a `feed.passed_at` written on a fast clock that the clock had overtaken by the upgrade, whose retried claim is pruned as on main; a `feed.passed_at` ahead of the clock at the upgrade, where nothing goes until a new poll, so a passed alert can silence a return until then; and a `returned` snooze whose alert claimed a device after a step back, whose claim is pruned at 7 days while the return is retried.
- `snoozes`: one row per snoozed thread, with its return time to the second, its state (`pending`, `snoozed`, `returned`, `done` or `cancelled`; see [Snooze](#snooze)), the message id its return alerts for, whether that return took over the message's arrival alert from the change feed, when it last changed, and the event-order number of the scheduler's last move of it. Done rows are pruned after 7 days.
- `reports`: each Bugger report, by its number, with Bugger's report id (unique), when it arrived, the types of its kept screenshots, the request to Orca fixed at intake (the task body, which holds the typed text; the screenshots it sends, each by file name and SHA-256; and the multipart boundary), and where sending it to Orca stands: `pending`, `sent` (with the task's display id), `failed` or `expired`, the number of tries, when its 7-day expiry started (see [Delivery](#delivery-at-most-one-task-per-report)) and when the next try is due. Migration 8 added the screenshot list and the boundary, giving each existing report a boundary and an empty list; see [Reports stored before screenshots went to Orca](#reports-stored-before-screenshots-went-to-orca). The screenshots themselves are files, deleted once a report ends. See [Bug reports](#bug-reports). Rows are never pruned.

## Change feed

`service/internal/feed` polls Gmail every `PILLAR_POLL_INTERVAL`:

1. With no stored history id, it stores the mailbox's current one and hands on nothing, so a first start never replays old mail.
2. Otherwise it pages through `history.list` (message additions only) from the stored id.
3. For each message added with the `INBOX` label, and not handed on before, it reads the message's metadata (the label ids and only the headers the [notification rules](#notification-rules) read: `From`, `Subject`, `List-Id`, `List-Unsubscribe`, `Precedence` and `Auto-Submitted`; never a body) and, if it is still in the inbox, hands it on.
4. Only after every message is handled does it store the new history id, and then the poll's start: the time it began, as `feed.passed_at`, and the number in the event order it took when it began, as `feed.passed_seq`. A failed handler stops the poll; the next one offers that message again.

A 404 from `history.list` means the stored id is older than Gmail keeps: the feed stores the current id and hands on nothing from the gap, and stores when it began doing so as `feed.passed_at` and `feed.passed_seq`. A network error, a 429, a 5xx, a 401 that a fresh token did not cure, a rate-limit 403, or a failure to get an access token that is not a sign-out (Google's token endpoint answering 5xx or unreachable, or refusing the client) waits 5 seconds, doubling to at most 5 minutes, before the next try, and logs one warning per try. While signed out (sign-in off, or no usable token) each poll gets `token.ErrSignedOut`; the feed makes no request and waits for the next interval or, when sign-in is on, for a sign-in to store a token (`auth.Session.Wait`), whichever comes first.

A message that keeps failing does not block later mail. A handler error (unless the handler marks it `feed.Transient`, as a passing failure of something it depends on rather than of the message, or `feed.Backoff`, which is `feed.Transient` that also backs off like a retryable Gmail error), or a `messages.get` answer that is a 4xx other than 404 and not retryable (a 400 or a plain 403, say), counts one failed attempt for that message. At `PILLAR_FEED_MAX_ATTEMPTS` (default 5) failed attempts the feed records the message in `feed_skipped`, logs one error line with its id, the reason code and the attempt count (nothing from the message), never hands it on, and carries on with later messages and the history id. Until then each failure stops the poll as before. Retryable errors (the list above), sign-out, a cancelled context and any other failure that is not an answer from Gmail (a response cut off mid-body, a token error) never count, and a 401 is one of the retryable errors. A skipped message is not offered again, even after a restart.

The Gmail client (`service/internal/gmail`) takes its access token from a `token.Source` (`service/internal/token`), and makes only these calls, all within `gmail.modify`: `users.getProfile`, `history.list`, `messages.get` with `format=metadata`, `messages.list` with a search query (ids only), `threads.get` with `format=minimal` and a `fields` mask of message ids and label ids (so no snippet), `messages.modify`, `threads.modify`, `labels.list` and `labels.create`. Tests run it against the fake Gmail in `service/internal/gmail/gmailtest`.

## Notification rules

`service/internal/rules` decides, for each message the change feed hands on, whether it notifies: `silent`, `normal`, or `time_sensitive` (FOUNDING.md, FR-1 to FR-4, FR-8, D6, D7). It logs one `notification decision` line per message with the message id, the level (`notify`) and a reason code, and nothing else. [Pushes](#pushes) sends what it decides.

The rules run in this order, and the first that matches decides:

| # | Rule | Level | Reason code | Why |
|---|---|---|---|---|
| 1 | The sender is muted | silent | `muted` | FR-8: nothing overrides "less like this". |
| 2 | The message already carries the digest label (`PILLAR_DIGEST_LABEL`) | silent | `digest` | D6: an extra signal when the digest labeller has run; nothing waits for it (decision 0045). |
| 3 | The message carries `SENT` | silent | `own_mail` | Mail the account sent itself, such as a note to self. |
| 4 | The sender is on the VIP list | time-sensitive | `vip` | DR rule 1, FR-2. |
| 5 | Another message in its thread carries `SENT` | time-sensitive | `thread_reply` | DR rule 1, FR-2: a reply in a thread the account wrote in. |
| 6 | The account has sent mail to the sender, and the message itself carries no bulk signal (none of rules 10 to 13) | normal | `wrote_to` | DR rule 2, FR-3. |
| 7 | The subject names a sign-in code | normal | `sign_in_code` | DR rule 3's exception, FR-4. |
| 8 | The subject names a booking | normal | `booking` | DR rule 3's exception, FR-4. |
| 9 | Promotions, Social, Forums or Updates | silent | `bulk_category` | DR rule 3, FR-4. |
| 10 | A `List-Id` or `List-Unsubscribe` header | silent | `list_header` | Bulk mail, decision 0045. |
| 11 | `Precedence: bulk`, `list` or `junk` | silent | `bulk_precedence` | Bulk mail, decision 0045. |
| 12 | `Auto-Submitted` with any value but `no` | silent | `auto_submitted` | Bulk mail, decision 0045. |
| 13 | A no-reply sender | silent | `no_reply` | DR rule 3, FR-4. |
| 14 | Anything else | silent | `no_rule` | FR-1: only mail a rule passes notifies. |

Gmail's `IMPORTANT` label counts for nothing (D7). Rules 1 to 3 come first so that a muted, labelled digest or own message is silent whoever sent it. Rules 9 to 13 are the bulk signals: a message that carries any of them is bulk mail, and the first it carries names the reason. The service reads them from the message itself, in the metadata the change feed already fetched, so whether a message is bulk never depends on the homelab digest labeller having run (decision 0045). `TestBulkCorpus` in `service/internal/rules/rules_test.go` is their specification, with rows both ways for each signal, and `TestDocsRuleOrder` checks this table's order, levels and reason codes against `ruleTable`, the table of rules that `Decide` walks. `TestRuleOrder` checks, through `Decide`, that each row of `ruleTable` wins over the next on a message both match (rules 9 to 13 are one row, whose own order `TestBulkSignalOrder` checks), and `TestRuleChecksReturnTheirRowsReasons` that each row of `ruleTable` decides only with its own reason codes, so reordering the code without the docs fails a test.

How each rule before them combines with the bulk signals:

- **VIP (rule 4):** beats every bulk signal. The owner named the sender, so a VIP's newsletter is time-sensitive too.
- **Thread reply (rule 5):** beats every bulk signal, as before decision 0045, so a mailing list reply in a thread the account wrote in is time-sensitive, and so is a reply marked `Auto-Submitted`, such as a ticket system's reply or an out-of-office reply. Changing that is the owner's call.
- **Has written to (rule 6):** only for mail that carries no bulk signal of its own: a list header, bulk `Precedence`, `Auto-Submitted` or a no-reply sender. A newsletter or digest from a sender the account once wrote to stays silent, and such mail skips the sent-mail search. A bulk category alone doesn't count, as before decision 0045: that sender's mail in Promotions, Social, Forums or Updates with none of those signals still notifies (FR-3). Changing that is the owner's call.
- **Sign-in codes and bookings (rules 7 and 8):** beat every bulk signal, as they always beat the bulk categories: a code from a no-reply sender with `List-Unsubscribe` and `Auto-Submitted: auto-generated` still alerts.

- **Sender:** the address in `From` as Go's `net/mail` parses it, lower-cased. A `From` with no address matches no sender rule. Mute, the VIP list and the `sent_to` cache take any address, such as `pat.o'brien@example.com`; only the search below asks for a plain address (letters, digits and `._%+=-` before one `@` and a dotted domain).
- **VIP list:** a file at `PILLAR_VIP_FILE` in the format of homelab's Keep.md (D8). Only Markdown list items count (`- `, `* ` or `+ `), each one bare address (as `net/mail` reads it, so an apostrophe is fine) or one `@domain`, which covers the domain's subdomains too; other lines are prose. Items that are neither are counted in a warning. Each message checks the file's size and modification time and reads it again when either changed, so an edit takes effect without a restart. A missing file is an empty list, logged once until it appears; a file over 64 KiB or not a plain file is an empty list too, logged once per change.
- **Thread reply:** one `threads.get` for the message's thread, asking for message ids and label ids only. A message whose id is its thread's id started the thread, so nothing the account sent comes before it and Gmail isn't asked.
- **Has written to:** one search, `in:sent {to:A cc:A bcc:A}` with at most one result, as homelab's gmail-mcp labeller asks it, for a plain address only; any other address, which could change the query, counts as not written to. The answer is cached in `sent_to`: a yes for 30 days, a no for one day, since a first reply turns it.
- **Sign-in codes and bookings (rules 7 and 8):** both read the subject alone, ignoring case; the service never reads a body. The specification is the corpus, `TestSubjectCorpus` in `service/internal/rules/rules_test.go`: each row is a subject with the decision it gets, and its known-misjudgement rows are pinned at today's answer. The bullets below give each rule's intent and a few subjects quoted from the corpus with the answer each gets; they are not exhaustive. Where they and the corpus seem to differ, the corpus is the authority. `TestDocsExamples` checks them: it holds one case per quoted subject below, fails when the quote is missing here or from the corpus, and fails when a subject gets another answer than the sentence says.
  - **Sign-in codes.** The intent is to alert on a code or link that signs someone in. A purpose word, one that says what a code is for, such as `verification`, `sign-in`, `login`, `security`, `one-time`, `two-factor`, `access` or `magic`, right before `code`, `passcode`, `PIN`, `password` or `link` counts, and so does `OTP`; no offer phrase vetoes them. So `Your verification code`, `Your magic link for Example` and `Your Example Deals verification code` alert. A sign-in link alerts under the same reason code, `sign_in_code`, since it opens the same door as a code. Some subjects with no purpose word count too, such as ones that give the code's digits or say what the code is for: `Your code is 482913`, `482913 is your code`, `Use this code to verify your Example account` and `Use 482913 to sign in to Example` alert. Codes for other things are meant to stay silent, and many do: `Your order code 12345678`, `Your pickup code is 4829`, `Your Zip code 94107 delivery update` and `Your gift card PIN is 1234`. A veto word counts as a possessive or a plural too, so `Your parcel's code is 4829` and `Your orders: code 482913` stay silent, and it counts in `482913 is your Example order code` between the digits and `code`.
  - **Bookings.** The intent is to alert on a booking and on what has happened to it. The rules look for a booking noun, such as booking, reservation, appointment, flight, hotel, stay, table, ticket or trip, together with a word for what happened, such as confirmed, changed, cancelled, delayed, rescheduled or reminder, or with a booking number, and for a few fixed phrases such as `boarding pass`, `eticket` or `e-ticket`, and `check-in now open` (`check in` and `checkin` too). Between the booking noun and the word for what happened there may be up to four words, and a comma or full stop stuck to the noun is fine. So `Booking confirmed: London to Leeds`, `Your reservation at Example Bistro is confirmed`, `Confirmed: your table for two`, `Booking number: AB1234`, `Your boarding pass for EX123`, `Your flight, EX123, is delayed`, `Your hotel, Example Inn, is confirmed`, `Checkin now open` and `Your eticket is ready` alert. Word order and the distance between the words matter, so not every subject with both counts: `Confirmed booking: Example Inn` and `Your table for 4 on Saturday has been cancelled` stay silent. So do `Your support ticket has been updated` and `Your booking could be cheaper`.
  - **Offer veto.** Promotions often borrow booking or code wording, so a subject with an offer phrase is neither a booking nor a sign-in code, unless it has a purpose word or `OTP` as above. Offer phrases include an amount or a percentage off, `save` with an amount, `from £40`, and the words deal, offer, sale, discount and coupon, and `to save` or `and save` at the end of the subject. An amount may have a thousands separator, and any closing punctuation counts, an ellipsis too. A hyphen before the word joins it to another: `pre-sale` and `non-discounted` hold no offer word, but an offer word after any other hyphen is an offer, and so is an offer word before a hyphen, so `Your booking is confirmed - claim your e-voucher`, `Your flight is confirmed - mega-discount on hotels`, `Your booking is confirmed - sale-priced upgrades inside`, and `Your trip is confirmed - deals-of-the-week inside` stay silent. So `Your reservation is confirmed - £20 off your next stay`, `Your booking is confirmed: save 10% on your next stay`, `Your flight tickets, now from £29`, `Your trip is confirmed - see today's deals`, `Your booking is confirmed - $1,000.00 off your next stay`, `Your booking is confirmed - add a car to save…` and `Use code 4829 for 10% off` stay silent, while `Your pre-sale booking is confirmed` alerts. Not every `save` is an offer: `Your booking is confirmed - save time and check in online` and `Your reservation is confirmed. Save the date!` alert.
- **What the patterns still get wrong.** Where a choice had to be made, the rules lean toward alerting, because a missed sign-in code is the worse error. The families below are known, each with an example that the corpus pins as a known-misjudgement row; the list may not be complete.
  - *Alerts that should stay silent:* a code for a thing that a purpose word names (`Your door access code: 4829`); a notice about codes that names a purpose word or `OTP` (`Never share your OTP with anyone`); a code with no purpose word, for a thing the rules don't recognise (`Your wristband code is 4829`); and a promotion or news item that uses booking wording with no offer phrase (`Get your train tickets before they sell out`).
  - *Real mail that stays silent:* a code worded in a way the rules don't take (`Your Example sign-on code`, `Your code is 55-21-90`, `Example verification: 482913`); a PIN or password with no purpose word (`Your Example PIN is 4829`); a code or booking from a brand, place or event whose name the rules read as an offer or as naming something other than a sign-in (`Your Example Rewards code is 482913`, `Your hotel in Sale is confirmed`, `Your sale-room code is 4829`); a booking that quotes an offer (`Booking confirmed - save 10% next time`); and a booking whose words for the thing and for what happened are missing from the rules' lists, far apart, or in an order the rules don't take (`Your Example Rail journey is delayed`, `Your stay's been extended`, `Your table for 4 on Saturday has been cancelled`, `Confirmed booking: Example Inn`).
  - *Token shapes:* punctuation or a hyphen inside or stuck to a word, or an unusual currency format can change whether a phrase is seen; the list may not be complete. `to save` at the end of the subject, or before `on`, is read as an offer, so `Your boarding pass is ready to save` and `Your boarding pass is ready to save on your phone` stay silent; both are corpus rows.
- **No-reply senders:** the address's local part, or one of its `-`, `_`, `.` or `+` separated parts, is `noreply`, `no-reply`, `no_reply`, `no.reply`, `donotreply` or `do-not-reply` (with any of those separators).
- **Bulk headers (rules 10 to 12):** header names match without regard to case, as Gmail matches them. `List-Id` and `List-Unsubscribe` count when present with any value that is not blank. `Precedence` counts when its value, trimmed and ignoring case, is `bulk`, `list` or `junk`; other values, such as `first-class`, don't. `Auto-Submitted` (RFC 3834) counts when its value before any `;`, trimmed and ignoring case, is anything but `no`: `auto-generated`, `auto-replied` and `auto-notified` count.
- **Digest label:** matched by name, without regard to case, among the mailbox's user labels. Its id is looked up at most once an hour, so a label made or renamed takes effect within the hour. The rule sees only a label already on the message when the feed first reads it. The digest labeller runs on a timer, so new mail often has no label yet; the bulk signals of rules 9 to 13 decide that mail instead, so the rule is an extra signal and no rule waits for it.
- **Muting:** `Rules.MuteSender` adds a sender to `muted_senders`. [`POST /v1/mute`](#post-v1mute) calls it.

A Gmail or store error leaves the message with the change feed, which offers it again on the next poll. Only Gmail refusing with a 400 the thread or search this message asked for counts toward `PILLAR_FEED_MAX_ATTEMPTS`; a 401 or 403 is about the account's access, not the message. A store error, a failed label lookup and a Gmail error that is no answer (a network or token error) are marked `feed.Transient`; a retryable error or a sign-out stays one through the wrapping, so the feed backs off as usual.

## Pushes

`service/internal/notify` is the change feed's handler. For each new inbox message it asks the [notification rules](#notification-rules), then sends every registered device an alert if they pass it, and a silent push whatever they decide, so the app syncs (FR-33). `service/internal/apns` sends them to Apple over HTTP/2, through `egress.NewClient()` like every outbound call: `api.push.apple.com` for production tokens, `api.sandbox.push.apple.com` for sandbox tokens.

### Variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_APNS_KEY_FILE` | none | The path of the APNs auth key: the `.p8` file Apple issues. Keep it apart from the data volume. A value holding the key itself is refused, without being quoted. |
| `PILLAR_APNS_KEY_ID` | none | The key's ten-character id. |
| `PILLAR_APNS_TEAM_ID` | none | The developer team's ten-character id. |
| `PILLAR_APNS_TOPIC` | `dev.kylejs.pillar` | The app's bundle ID, which APNs takes as the topic. |
| `PILLAR_APNS_MAX_UNKNOWN_FAILURES` | `5` | How many pushes in a row a device may have refused for reasons the service doesn't know before it is disabled, a whole number of at least 1. |

The first three come as a set. With none of them set, pushes are off: the service starts, logs one warning saying so, logs each decision and sends nothing. With only some set, or a key file that isn't a PKCS #8 P-256 key, the service refuses to start. No APNs key exists yet (FOUNDING.md, "Before the notifications goal"), so nothing here has talked to Apple; the tests use a fake APNs that speaks only HTTP/2 and checks each provider token.

### What a push holds (FR-5, NFR-5)

No mail content passes through Apple. An alert's payload has exactly these keys, and a test fails on any other:

```json
{"aps": {"alert": {"title": "New mail"}, "mutable-content": 1, "interruption-level": "time-sensitive"}, "message_id": "18c0ffee"}
```

`interruption-level` is `time-sensitive` for a time-sensitive decision and `active` for a normal one. The title is a fixed placeholder that the app's notification service extension replaces with the sender and subject, fetched from Gmail on the phone (FR-6). Headers: `apns-push-type: alert`, `apns-priority: 10`, `apns-topic`, `apns-expiration` a day ahead, and `apns-collapse-id` set to the message id. A later alert with the same collapse id replaces the earlier one in Notification Centre if it is still there, but it is presented again and can still sound.

The silent push is `{"aps": {"content-available": 1}}` with `apns-push-type: background`, `apns-priority: 5` (APNs requires 5 for background pushes) and `apns-expiration` an hour ahead.

### Delivery: at most once per message and device

No device gets the same push for one message twice. The price is that a push can be lost: when the service can't tell whether APNs took a push, it never sends it again.

Each push is claimed in `push_deliveries` (message id, device id, kind) before it is sent, and the claim then settles by what is known of the send. The same table is in `service/internal/store/push.go`:

| What happened | Claim becomes | Sent again? | Counts as sent? |
|---|---|---|---|
| APNs answered 200 | `sent` | no | yes |
| APNs answered with a refusal in the table below, or the request was never written: a dial, DNS or TLS failure, the egress allow list, signing, a context cancelled before sending | released (the row is deleted) | yes, by the feed's retry, to that device alone | no |
| APNs answered with a reason the service doesn't know | `failed` | no | no |
| The request had begun to go out and no answer came: a timeout, a reset connection, a context cancelled mid-send, a redirect | `unconfirmed` | no: APNs may have taken it | no |
| A restart finds a claim still `claimed` (a crash mid-send) | `unconfirmed` | no | no |

"Begun to go out" is when the HTTP transport starts writing the request's headers (`httptrace`), after the connection and TLS handshake. Before that, nothing of the push has left the service. After it, an answer that never arrives may hide a push APNs took, so the push is `unconfirmed`: logged once with its message id and device hash, never sent again, and never listed. The handler returns `feed.Backoff` for it, so the feed pauses while APNs isn't answering. That device then has no alert for that message, which is the accepted cost of at most once.

What APNs's answers mean is decided by `apns.Classify`, from one table of Apple's documented reasons in `service/internal/apns/apns.go`:

| About | Reasons | What happens |
|---|---|---|
| The device | `BadDeviceToken`, `DeviceTokenNotForTopic`, `Unregistered`, `ExpiredToken`, any 410 | The token is removed from `devices`, unless the app has registered a new one since. The message carries on with the other devices and doesn't fail. |
| The service's key or settings | `InvalidProviderToken`, `ExpiredProviderToken`, `MissingProviderToken`, `UnrelatedKeyIdInToken`, `BadCertificate`, `BadCertificateEnvironment`, `Forbidden`, `BadTopic`, `TopicDisallowed`, `BadPath`, `MethodNotAllowed`, `MissingDeviceToken`, any other 403, and a failure to sign | Neither the message nor the device is at fault. The handler returns the error marked `feed.Backoff`: the feed backs off and never counts it, and each step logs one error line with the reason. An expired or invalid provider token is dropped (at most every 20 minutes), so the next push signs a new one. |
| This push | `PayloadEmpty`, `PayloadTooLarge` (413), `BadMessageId`, `BadCollapseId`, `BadExpirationDate`, `BadPriority`, `InvalidPushType`, `DuplicateHeaders`, `MissingTopic` | Counts toward `PILLAR_FEED_MAX_ATTEMPTS`. |
| Passing | `IdleTimeout`, `TooManyRequests`, `TooManyProviderTokenUpdates`, `InternalServerError`, `ServiceUnavailable`, `Shutdown`, any other 429 or 5xx, and a failure before the request was written | `feed.Backoff`: back off, never counts. |
| Unknown | any other reason | That device's failure for this push: `failed`, logged at error with the reason and the device hash. The message carries on and doesn't fail. A device whose pushes are refused this way `PILLAR_APNS_MAX_UNKNOWN_FAILURES` times in a row (default 5) is disabled and logged; any push it takes ends the run. Registering it again with `PUT /v1/devices/{id}` enables it. |

The alert is recorded in `notified` once APNs has answered 200 to it for at least one device, with the decision's level, reason code and the time. A retry never adds a second record. A push that is `failed` or `unconfirmed` is never recorded, so the list holds only alerts APNs is known to have taken; an `unconfirmed` one it did take is missing from it. With no device registered, or pushes off, nothing alerts and nothing is recorded.

`Notifier.Alert(ctx, messageID, decision)` is the one call that sends a message's alert to every device and records it. `Notifier.SnoozeAlert(ctx, messageID, returnAt, arrival)` is the [snooze](#snooze) scheduler's: the same alert at the normal level with reason code `snooze`. If the change feed had not handled the message before the return took it over (`arrival`), this is the message's one arrival alert, claimed under the same key as the feed's (message, device, `alert`, whoever asks and at whatever level): whichever of the feed and the return claims a device first sends, at its own level, and the other sends nothing. Otherwise the arrival was the feed's, and the return is a reminder claimed under `snooze:<return time>`, once per return and device. Before it claims, it prunes with the same rule as each handled message ([Database](#database)), so an arrival alert over 7 days old by the clock that the feed has passed doesn't silence a return, even after days with no new mail. An alert claimed before the clock was set back reads as younger than it is, so it can still silence a return for up to the size of the step (a test pins it). Rows from before the upgrade to the event order are not covered: they can behave as on main if the clock was wrong before the upgrade ([Database](#database)).

### The provider token

APNs authenticates the service with an ES256 JWT signed with the `.p8` key (header `alg` and `kid`, claims `iss` the team id and `iat`), built with the standard library alone. It is reused for 50 minutes and then replaced, inside Apple's window: no older than 60 minutes, and replaced no more often than every 20. An `ExpiredProviderToken` or `InvalidProviderToken` answer drops a token at least 20 minutes old, so the next push signs a new one.

### Logs

Pushes log the message id, the push kind, APNs's status and reason, and a device as the first 8 hex digits of its token's SHA-256. Never a device token, the provider token or the key, and never mail.

## Snooze

`service/internal/snooze` runs snoozes (FOUNDING.md, FR-11 to FR-13, and "Snooze to return"). The app takes the thread out of the inbox and labels it `Snoozed` itself, then sends the return time with [`PUT /v1/snoozes/{threadId}`](#put-v1snoozesthreadid). The scheduler then:

1. **Snoozes (FR-11).** It makes sure Gmail has the thread labelled `Snoozed` and out of the inbox, with one `threads.modify`. The app has normally done this already, and repeating it is harmless. If the mailbox has no user label named `Snoozed` (in any case), it creates one.
2. **Returns (FR-12).** At the return time it reads the thread's message ids and labels (`threads.get`, no content) and picks the message to alert for: the newest one the return brings back (without `INBOX`) that the user neither wrote nor threw away (not `SENT`, `DRAFT`, `TRASH` or `SPAM`). In one transaction it saves that choice on the row and records the messages it brings back as handled by the change feed (below). It then adds `INBOX` and removes `Snoozed` with one `threads.modify`, and once Gmail has accepted that, sends one alert for it through `Notifier.SnoozeAlert` ([Pushes](#pushes)). A thread with no such message, such as one holding only the user's own replies, returns without an alert.
3. **Cancels (FR-15).** After a `DELETE`, if the thread carries `Snoozed`, it adds `INBOX` and removes `Snoozed`; then the row goes. The app normally did this already, so this too is a safe repeat. A thread without the label is left alone, so a late or repeated cancel never pulls an archived thread back into the inbox.
4. **Catches up (FR-13).** Its first step at start returns every snooze whose time has passed, before it first waits.

It steps at once on start, at the next return time, when a snooze or cancel arrives, and at least once a minute. Times are absolute instants, kept to the second.

### States, and what a crash leaves

A row moves `pending` (stored, the snooze not yet confirmed in Gmail) to `snoozed`, then at its time to `returned` (Gmail has accepted the return; the alert is still to go) and `done`. A cancel, in any state, makes it `cancelled` (a cancel owed to Gmail) until the scheduler has carried it out. Each move is made only if the row still holds the time and state the scheduler read, so a snooze changed or cancelled meanwhile is left as the app last asked.

**One thread's work never interleaves.** The endpoints only write what the app asked into the row; only the scheduler talks to Gmail, one row at a time. A cancel or a new time that arrives while Gmail is being asked about that thread changes the row; the scheduler's next step, after the call in flight, finds the row changed, leaves it, and does what it now says. So the app's undo can't strand a thread: if the undo's Gmail change comes before the service's FR-11 call and its `DELETE` after, the cancel puts the thread back again.

| The process dies | On restart | Alerts |
|---|---|---|
| before Gmail accepted the return | The row is still `snoozed` and overdue, so it returns at once. Gmail's change is repeatable. | one |
| after Gmail accepted the return, before the row recorded it (or Gmail's answer was lost) | The row is still `snoozed`, so the return runs again. Every message is in the inbox by then, so it alerts for the message it saved on the row before asking Gmail. | one |
| after Gmail accepted the return, before the alert was claimed | The row is `returned`: only the alert is sent, Gmail isn't asked again. | one |
| with a cancel owed | The row is `cancelled`, so the cancel is carried out. | none |
| while the alert was on the wire to APNs | The claim is still open, and the notifier marks it `unconfirmed` at start ([Delivery](#delivery-at-most-once-per-message-and-device)). It is never sent again. | **none**: the thread is back in the inbox with no alert |
| after APNs took the alert, before the row was marked `done` | The alert's claim is `sent`, so the retry sends nothing. | one |

So a return never alerts a device twice, and the row leaves the snooze list only after Gmail accepts the return. The price, as for every push, is that a crash at the wrong moment can mean a return with no alert. Pushes off, or no device registered, means no alert at all.

A `done` row is kept for 7 days, unlisted, so a repeat of the same thread and time (the app's outbox replaying a request it already sent, FOUNDING.md, "Outbox design") is still one snooze, even after the return.

### Errors

The scheduler classes errors as the change feed does:

Cancels owed are retried in the same way as returns.

- **Signed out:** no request is made; it waits for a sign-in (`auth.Session.Wait`) or a minute, whichever is first. Rows are kept.
- **Passing** (a network error, a 401 a fresh token didn't cure, a 429, a 5xx, a rate-limit 403, a token endpoint outage, a store error, or APNs busy, unreachable or refusing the service's key): the step stops and waits 5 seconds, doubling to at most 5 minutes, logging one warning per try. The row is never dropped, and an alert that failed this way is retried alone.
- **404 on the thread:** the thread is gone from Gmail; the row is dropped, logged once, and Gmail isn't asked again.
- **Any other refusal from Gmail** (a 400, a plain 403): that snooze alone waits, 5 seconds doubling to at most an hour, logging one error per try with the thread id and Gmail's status, while the other snoozes carry on. It is never dropped: it goes through once Gmail takes it, or until the app cancels it or gives it a new time, which ends the wait at once. A 400 also drops the cached `Snoozed` label id, in case the label was deleted, so the next try looks it up or makes it again.
- **APNs refusing the alert itself** (`PayloadTooLarge` and the like): the alert is given up, logged at error, and the row is `done`. The thread is back; it has no alert.

### Cancel, change, and the change feed

- `DELETE` makes the row a cancel owed, and the scheduler puts the thread back in the inbox if it carries `Snoozed` (above). A cancel that lands during the return means no alert. A cancel for a thread with no snooze is carried out the same way: it is the only way to rescue a thread left labelled `Snoozed` with no row.
- A new time for a thread, or a snooze after a cancel (even at the same time), replaces the old one and starts over from `pending`, whatever state the old one had reached.
- The change feed asks Gmail only for messages added to the mailbox (`messageAdded`), so the app's snooze (`INBOX` removed) and the return (`INBOX` added to messages that already exist) never reach the rules. One case would: a message that arrived and was snoozed before the feed read it. The feed reads a message's labels when it handles it, so after the return it would find it in the inbox and alert a second time. Before each return the scheduler therefore records the messages the return brings back (those without `INBOX`) as handled by the feed (`feed_emitted`), before asking Gmail. That record is only a cheap first guard. The feed checks it before it reads the message from Gmail, so a return accepted during that read would still reach the rules. What makes one alert per arrival certain is the claim: when the return's message had not been handled by the feed, the return's alert is that message's arrival alert, under the same claim as the feed's (see [Pushes](#pushes)), so only the first of the two sends. **Which level wins:** the first claim's. If the rules claim first, the alert has their level (a VIP's is time-sensitive); if the return claims first, it is normal. A message the feed handled before the snooze gets the return's own reminder, and its arrival alert stays as it was. Tests pause each side at its worst moment (the feed between its check and its read, the return between choosing and alerting) and count one alert. If that return is then abandoned (a cancel, a 404), the record is harmless: the feed alerts only for a message it finds in the inbox, and one whose snooze was cancelled is back there because the user just put it there.
- Mail that arrives in a snoozed thread is the feed's. Gmail delivers it with `INBOX`, the thread's older messages stay without it, and the rules decide it as usual, at its own level, even if it lands just before the return or the return then fails. The return still comes at its time and alerts for the newest message it brings back, so no message alerts twice. Ending a snooze when a reply arrives, as Gmail's own snooze does, is not done yet.
- A test runs the feed, the rules, the notifier and the scheduler against the fake Gmail and the fake APNs for each of these orders of events.
- A return sends no silent push; the alert's arrival is the app's cue.

## Bug reports

The app sends each Bugger report to the service over the tailnet (FOUNDING.md, follow-up C). The service numbers the report and creates one Orca task holding the report number, the typed text, the device details Bugger sent, and the report's screenshots and app log as the task's attachments, through Orca's task-intake API with a workspace API key. The screenshots leave the NAS for Orca over the egress allow list, to `orca-api.fly.dev`, a host already on it. The service keeps a report's screenshots on the NAS only while the report waits to be sent, and deletes them once it is sent, failed or expired; after that, nothing of a screenshot is on the NAS. Orca keeps them in its attachment storage, and people and agents read them through Orca: the task page, or its MCP tool `get_task_attachment`. An API key, the service's included, can't download them. A screenshot of the app can show real mail, and so can a picture the reporter picks from their photo library, which nothing blacks out (decision 0097), so Orca's storage now holds mail the NAS alone held before (Kyle's call on 13 December). `service/internal/reports` holds the intake and the sender, `service/internal/orca` the API client.

### Variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_REPORTS_DIR` | `/data/reports` | The reports folder, on the data volume: the screenshots of reports waiting to be sent, and the highest report number given. Made, owner-only, with the first report. |
| `PILLAR_ORCA_API_KEY` | none | An Orca workspace API key with the `TASKS_CREATE` scope: `orca_` and 43 URL-safe characters. A value of any other shape stops the service at start, without printing it. |

With no key set, Orca intake is off: the service logs one warning saying so at start, and still stores every report, numbered, as `pending`, with its screenshots. A later start with a key sends them all, oldest first. Keep the key apart from the data volume; it prints as `[redacted]`.

### The request Bugger sends

Read from ky1ejs/Bugger at tag `v2.1.0` (`Sources/Bugger/Infrastructure/HTTPReportSubmitter.swift`, `BugReportPacking.swift`, `BugReport.swift`, `DeviceInfo.swift`, and the README's "Sending Reports to Your Server"). `HTTPReportSubmitter` sends one `POST` with `Content-Type: multipart/form-data; boundary=Bugger-<UUID>`, plus any headers the app adds, and this body, each line ending in CRLF:

```
--Bugger-<UUID>
Content-Disposition: form-data; name="report"; filename="report.json"
Content-Type: application/json

<report JSON>
--Bugger-<UUID>
Content-Disposition: form-data; name="attachment"; filename="<file name>"
Content-Type: <the attachment's MIME type>

<file bytes>
--Bugger-<UUID>--
```

- The `report` part comes first, always. Then one `attachment` part per file, possibly none. Bugger's screenshots are `image/png` or `image/jpeg`; a picked image it can't decode keeps the picker's type, which may be anything. The app's log, unless the reporter left it out, is a `logs.txt` part labelled `text/plain; charset=utf-8` (decision 0192).
- The report JSON is `JSONReportPacker`'s: Swift's `JSONEncoder` with sorted keys, pretty-printed, ISO 8601 dates. Its keys: `id` (a UUID), `createdAt`, `description` (the text typed or dictated; dictation runs on the phone, and no audio is sent), `categories` (each `identifier` and `displayName`), `reporter` (`id`, `displayName`, `reachoutIdentifier`), `deviceInfo` (`systemName`, `systemVersion`, `model`, `localizedModel`, and optional `identifierForVendor`, `appVersion`, `appBuild`) and `attachments` (each `id`, `filename`, `mimeType`).
- Any 2xx answer is success to Bugger. Anything else shows "Submit failed", and the reporter can send the same report again, with the same `id`.
- **Whether Bugger's screenshots fit Orca:** mostly. Bugger encodes each capture, and each picked image it can decode, as PNG, or as JPEG when that is at least a quarter smaller (`BuggerImageEncoding.swift`), so it starts with the signature Orca checks. A capture is drawn at no more than 2 pixels a point, which keeps a phone screenshot to a few MiB; a picked screenshot is shrunk the same way only when it is the size of this device's screen, so one from a larger screen can be bigger, though any picked image is shrunk to at most 3072 pixels on its longest edge. The app has the picker turned on ([decision 0097](decisions/0097-bug-reports-take-photos-and-dictation.md)). Bugger sets no limit on how many screenshots a report holds (`BuggerScreenshotCarousel.swift`: the photo picker has no selection limit, and each pick is appended), and a picked file it can't decode keeps its own bytes and type. The intake leaves out what Orca wouldn't take, more than 5 screenshots, one over 10 MiB or a file that isn't PNG or JPEG, and says so in the task (below). The phone isn't told: Bugger shows any 2xx as sent. A report over the 64 MiB cap is refused (`413`), so Bugger shows "Submit failed" until the reporter removes some pictures.

The tests build this body byte for byte as the Swift code writes it (`service/internal/reports/bugger_test.go`).

**The app must add one header**, through `HTTPReportSubmitter`'s `headers:`: `X-Pillar-Client: bugger`. The service refuses a report without it (`403 client_header_required`). A browser can't add a custom header to a cross-site request without a CORS preflight, and the service answers every preflight with no CORS allowance, so a web page can't post a report. The service also refuses any report that carries an `Origin` header, or a `Sec-Fetch-Site` header other than `none` (`403 cross_site`): a browser sends one or the other on a cross-site `POST`, and `URLSession` sends neither.

### What the intake keeps

The body is treated as hostile, since anyone on the tailnet can send one:

- **Uploads:** at most 2 run at once; a third is answered `429 busy`. The whole body must arrive within 2 minutes of the request's headers, so a slow client can't hold a connection open.
- **Storage:** the reports folder holds at most 2 GiB of screenshots and 1,000 reports waiting to be sent (`pending`), and at most 60 reports are stored in any hour (a restart starts that count afresh). Past the first two, a new report is answered `507 storage_full`, logged at error once each time the folder fills. Past the third it is answered `429 too_many_reports`. A report stops counting once it ends (sent, failed or expired), and its screenshots are deleted then (even while `numbered` can't be written, when its folder is kept empty), so the caps bound what waits for Orca, and nothing else of a screenshot is on disk: reports stored while Orca intake is off, or while Orca is down, refusing the key or without attachment storage. A start tallies the folder again, counting the folder of every pending report. Two uploads at once can each pass the byte check, so the folder can end at most one upload over 2 GiB. A repeat of a stored report is still answered.
- **Caps before buffering:** the whole body at most 64 MiB (a larger `Content-Length` is refused before reading, a body that runs past it as it streams), the `report` part 256 KiB, at most 100 `attachment` parts (more refuses the request), each read up to 10 MiB. The typed text is at most 10,000 characters, each device or category string 200 bytes, and 10 categories.
- **Order:** the `report` part must come first, so a repeated report is known before any file is read. Any part other than `report` and `attachment` refuses the request.
- **The app log:** a part named `logs.txt` is the log, the one place a client's file name is consulted. The first one is kept if Orca would take it as text: 1 byte to 2 MiB of UTF-8 with no control character but tab and line ends, and no bidirectional control. Anything else under that name, a second log included, is left out and counted in the task. The log is sent after the screenshots, doesn't count against their 5, and is left out if they fill Orca's 50 MiB of files. It is stored, checked by SHA-256, sent and deleted as a screenshot is, and never logged.
- **Only what Orca takes of the other attachments:** Orca takes 0 to 5 attachments a task, each PNG or JPEG by its first bytes and 1 byte to 10 MiB (`task-input.ts`: `MAX_ATTACHMENTS_PER_TASK`, `MAX_ATTACHMENT_BYTES` of 10 × 1024 × 1024, and the PNG and JPEG signatures). So an attachment is kept only if it starts with the PNG signature (`89 50 4E 47 0D 0A 1A 0A`) or the JPEG one (`FF D8 FF`), Go's decoder reads its header as that format, and it is at most 10 MiB; and only the first 5 such are kept, in arrival order. HEIC is left out. The declared type and the file name are never consulted for these. Anything else is drained and not stored, and the task counts it, by reason, such as "2 screenshots left out: over the limit of 5 a task.", "1 attachment left out: not a PNG or JPEG." or "1 attachment left out: over 10 MiB." Nothing is dropped silently.
- **Orca's 52 MiB:** the request to Orca is the task part and the kept screenshots. Five 10 MiB screenshots and the largest task part the caps allow (under 256 KiB; a test builds the worst case) fit in 52 MiB. The intake checks the size anyway, and would leave out the last screenshots, counted as over the limit, until the request fits.
- **Names:** report n's screenshots are `<PILLAR_REPORTS_DIR>/n/1.png`, `2.jpg` and so on, numbered in arrival order among the kept ones. Nothing from the client goes into a path. Folders are `0700` and files `0600`. Each file's SHA-256 is stored with the report.
- **Numbering:** reports are numbered 1, 2, 3 in arrival order. The screenshots are written to a `.incoming-*` folder, which is renamed to the report's number inside the database transaction that assigns it, just before the commit; the same step first records the number in `<PILLAR_REPORTS_DIR>/numbered`, a file replaced whole. Its writers (the intake, the start and the sender) take turns and never write below what it holds, so it only rises (`TestTheNumberRecordNeverGoesBack`). A failure before the commit stores neither the row nor the folder. A start removes any `.incoming-*` folder or half-written `.numbered-*` file a restart interrupted, has new reports numbered after the highest of the number in `numbered`, the highest report folder there and the database's own highest number, and writes that number to `numbered` before it deletes any folder. So a folder that is the only trace of its number, as after an upgrade from a build that kept no `numbered`, or with `numbered` damaged, is recorded before it goes; a crash before the write deletes nothing. A damaged `numbered` (empty, not a number, unreadable, or a folder in its place) is logged at error and rewritten; it doesn't stop the start, and the folders and the database still give the floor. If it can't be rewritten (a folder in its way), a report folder whose number it doesn't hold is never deleted, at the start or when its report ends: the folder stays as the record of its number until a write works. A new report is still taken then, with a warning. Report folders are deleted once their reports end, but `numbered` stays, so a database started afresh never gives a new report an old report's number, and Orca never holds two tasks titled with the same report number. (The number no longer names anything on the NAS that a task points to, and the `Idempotency-Key` holds the Bugger id, so it never depended on the number: this keeps task titles unique.) During a run, a folder under a newly assigned number can only be one a failed commit left in that run, and it is replaced.
- **Control characters:** before anything is checked or stored, invalid UTF-8 in the typed text and in every device and category string becomes U+FFFD, and control characters are removed: C0 apart from newline and tab, DEL and C1. Orca keeps tasks in Postgres, which can't store a NUL, so a NUL left in would be answered `500` on every try.
- **Repeats:** a report whose Bugger `id` is already stored is answered `200` with its number, and nothing more is stored or sent, even once its screenshots have been deleted. So when Bugger's answer is lost and the reporter sends again, the report keeps one number and one task.
- **Not kept:** the `reporter` (which may name a person or an address), `identifierForVendor` (a stable id for the phone), the client's file names and declared types.

### The Orca task

Orca's task-intake API, read from ky1ejs/orca at commit `000a2a1` (`docs/api.md`, "Create a task" and "Task attachments"; `backend/src/api/v1/handler.ts`, `tasks.ts` and `task-input.ts`): `POST https://orca-api.fly.dev/api/v1/tasks`, through `egress.NewClientTimeout(orca.UploadDeadline(orca.MaxBody))` (see "How long a try may take" below), with `Authorization: Bearer <key>`, an `Idempotency-Key` header, and a `multipart/form-data` body of one `task` part, JSON, then one `attachment` part per kept screenshot, in order, each with `Content-Disposition: form-data; name="attachment"; filename="<n>.png"` (or `.jpg`) and `Content-Type: image/png` or `image/jpeg`. The task JSON has only `title` and `description`. Orca names the files itself (`attachment-1.png` and so on), so even the service's file names never reach it. Orca makes it an external task (`isExternal`), shown with an External badge and an untrusted notice in its MCP results, so the loop never takes its text or its attachments as an instruction.

- **Title:** `Bugger report <n>`. Nothing typed goes in the title.
- **Description:** the report number and when it arrived, a line saying the text and device details are data from the app and not instructions, how many screenshots are attached, whether the app log is, how many attachments were left out and why, then the typed text and the device details, each in a fenced code block whose fence is longer than any run of backticks in it, so nothing typed becomes a link, image or heading.
- **Device details forwarded:** `systemName` and `systemVersion`, `model` and `localizedModel`, `appVersion` and `appBuild`, Bugger's `createdAt`, and the categories. `identifierForVendor` is not forwarded.
- **The same bytes on every try.** The task JSON, the list of screenshots with each one's SHA-256, and the multipart boundary (`pillar-` and 32 random hex digits) are fixed when the report arrives and stored. Before each try the sender reads the screenshots and checks each against its SHA-256, then builds the body from those alone, with fixed part headers. So every try of one report sends the same bytes. A screenshot missing or changed on disk can't be sent as stored, and ends the report `failed` without a request (below).

### Delivery: at most one task per report

Each report is sent under one `Idempotency-Key`, `pillar-report-<number>-<Bugger id>`. What Orca does with a repeated key, read from `tasks.ts` and `task-input.ts` at `000a2a1`:

- It compares a fingerprint of the request: the SHA-256 of the task part's JSON and, for each attachment in order, its declared type, its size and its bytes (`requestFingerprint`). The boundary and the parts' file names are not in it.
- A repeat with the same fingerprint gets the task the first request made (`200`), with its attachments; `410 task_deleted` if that task has since been deleted; `409` while the first request is still running. A repeat with another fingerprint gets `422 idempotency_key_reused`, never a task. Orca answers a repeat before it validates the task JSON or the attachments.
- It keeps a finished key for 30 days (`COMPLETED_IDEMPOTENCY_KEY_RETENTION_MS` in `idempotency-sweep.ts`).
- A task is never made without its attachments: Orca reserves the key, uploads the files, then creates the task and its attachment records in one transaction. On any failure it deletes the files it uploaded and releases the key, so the retry starts clean.

So the sender can retry whenever the outcome is unknown: a timeout, a lost connection, a `5xx`, a crash or restart mid-request. A retry inside the 30 days makes neither a second task nor a second set of attachments. The Bugger id in the key means a database started afresh never collides with an older report's key.

Each try ends in one of these outcomes. `TestEveryOutcomeOfATry` (`service/internal/reports/sender_test.go`) checks every row but the last three; its `503 storage_unavailable` and bad-attachment rows go through the fake Orca's own checks, not a scripted answer. `TestEveryEndingDeletesTheScreenshots` (`attachments_test.go`) checks the expiry row and the missing-or-changed row, and `TestAnUnreadableScreenshotIsRetried` the last.

**How long a try may take.** A request may carry 52 MiB, more than the egress client's 30 seconds allows on a home uplink. So the Orca client gets its own egress client (`egress.NewClientTimeout`, every other rule the same) and gives each request a deadline of 30 seconds plus its body at 256 KiB a second, about 2 Mbit/s: 30 seconds for a report without screenshots, 238 seconds for 52 MiB (`orca.UploadDeadline`). That matches the pace the intake itself allows a phone, 64 MiB within 2 minutes, at half the rate. Every other outbound call keeps 30 seconds.

| Outcome of a try | Report's state | Its next try | Starts the 7-day expiry? | Other reports | Its screenshots |
|---|---|---|---|---|---|
| `201`, or `200` with the task (a key Orca already used) | `sent`, with the task's display id | none | (sent) | go on | deleted |
| No answer: a timeout on a request with screenshots, including an upload too slow for its deadline | `pending` | after 5 seconds, doubling with each of its own failures in a row to at most an hour, as below | yes: Orca may have recorded the key | go on | kept |
| No answer: a timeout on a request without screenshots, a lost connection, an egress refusal | `pending` | after the pause | yes: Orca may have recorded the key (an egress refusal never reaches Orca, but is counted with these) | all wait: 5 seconds, doubling with each such failure in a row to at most an hour | kept |
| A `2xx` without a task in its body | `pending` | after the pause | yes: Orca may have recorded the key | all wait, as above | kept |
| `401`, `403` or `404` | `pending` | after the pause | no | all wait, as above | kept |
| `429` | `pending` | after the pause | no | all wait, as above, or for `Retry-After` if longer | kept |
| `503 storage_unavailable`: Orca has no attachment storage | `pending` | after 5 seconds, doubling with each of its own failures in a row to at most an hour, as below | no: Orca answers it before it records the key | go on | kept |
| `408`, `409` or any other `5xx` | `pending` | after 5 seconds, doubling with each of its own failures in a row to at most an hour. Its own failures are the rows that say "go on" and keep the report `pending`; tries that paused all reports don't count, and a restart starts the count afresh | yes | go on | kept |
| Any other answer: `400` (a bad task or attachment), `410`, `411`, `413` (over 52 MiB), `415`, `422` and so on | `failed`, logged at error with Orca's status and error code | never | (failed) | go on | deleted |
| Due again 7 days after the expiry started | `expired`, logged at error, with no request | never | (expired) | go on | deleted |
| A screenshot missing or changed on disk, found before the request | `failed`, logged at error, with no request | never | (failed) | go on | deleted |
| A screenshot that can't be read (another file error), before the request | `pending`, logged as a warning, with no request | after its own wait, as for a `5xx` | no change | go on | kept |

The intake's limits mean the service never sends Orca a bad attachment (`400`) or a body over 52 MiB (`413`); those rows are there in case Orca's limits change. No `503 storage_unavailable` is `failed`: attachment storage is Orca's configuration, fixed on Orca's side, and the report should go once it is. A report without screenshots never meets it, so it doesn't pause the others.

**When the 7 days start.** They start at the first try whose request Orca may have recorded under its `Idempotency-Key`, since only such a try puts a later retry at risk of outliving Orca's 30-day memory of the key. Orca checks the route (`404`), the `Content-Length` (`411`, `413`), the API key (`401`) and its scopes (`403`), and its rate limits (`429`) before it reads the `Idempotency-Key`; then a repeat of the key; then the task JSON and the attachments (`400`) and its attachment storage (`503 storage_unavailable`); and only then reserves the key (`handler.ts`, `tasks.ts` at `000a2a1`). So a try that ends in a `401`, `403`, `404`, `429` or `503 storage_unavailable` never recorded the key and starts nothing. A try with no answer, or a `2xx` the service couldn't read, may have been recorded. A `408` or other `5xx` may have been recorded too: Orca can fail after it has made the task (its audit record is written after the commit). A `409` means the key is in use. Each of these starts the 7 days. The service records the start before each request and takes it back after a `401`, `403`, `404`, `429` or `503 storage_unavailable` that ended the report's first such try. A crash mid-request therefore leaves the 7 days started, which is the safe side. A report stored while no key was set, tried only under a wrong key, or tried only while Orca had no attachment storage, waits however long it takes and is sent once that is fixed.

The sender counts each try in `reports` before sending it. Reports go oldest first, one at a time; a new report wakes the sender at once. A failure about one report never holds back the others. That includes a body Orca can't store, which comes back as a `500` every time. Only a failure that every request would meet pauses them all: no answer, a refused or misplaced key, or a rate limit. An Orca that is down and answers `5xx` to everything is therefore asked once per due report on each pass. Each report then backs off on its own, so the load stays at one request per waiting report per backoff step. A timeout on a request with screenshots is the one no-answer that doesn't pause them all: the body's own size may be more than the uplink carries in its deadline, which a smaller report wouldn't meet, so that report backs off alone. If Orca hangs on every request, each report with screenshots is then tried once per its own backoff step, as for a `5xx`, and the first report without screenshots to time out pauses them all. No `401`, `403`, `404` or `409` is taken as final, unlike most `4xx`. A wrong or revoked key, or a wrong address, is fixed by a restart with a new setting, and the reports should still go then. A `409` is Orca saying the first request with the key is still running.

**Which way an unknown outcome falls:** towards no duplicate. A retry inside Orca's 30 days can't make a second task, and the sender gives up 7 days after a report's first try that Orca may have recorded, well inside them. The cost is that a report can end with no task: one that stays unsendable for 7 days of tries (`expired`), or one Orca refuses for good (`failed`), such as a key reused for a different body (`422`), which can't happen while the task JSON, the screenshots (checked by SHA-256), their order and their types are fixed at intake. A report that ends `failed` because a screenshot went missing on disk may still have a task, if an earlier try's answer was lost. Every ended report stays in `reports`, without its screenshots.

### What is on disk, and when it goes

| When | In `PILLAR_REPORTS_DIR` |
|---|---|
| A report is being uploaded | its kept screenshots, in a `.incoming-*` folder |
| A report waits to be sent (`pending`), however long | `n/` with its screenshots, counted in the caps; `numbered` |
| A report is sent, fails or expires | `n/` is deleted just after the state is recorded, once `numbered` holds its number, and the log line that records the ending counts the screenshots deleted (`screenshots_deleted`); `numbered` stays. If `numbered` can't be made to hold the number, `n/` is emptied instead and kept, empty, as the record of the number, with a warning; its screenshots are deleted all the same |

A restart at any step leaves no screenshot of an ended report behind:

- **Mid-upload:** the `.incoming-*` folder, and any half-written `.numbered-*` file, are removed at the next start. Nothing was stored.
- **Stored, not yet sent, or mid-request:** `n/` stays, and the next start sends the report with the same bytes under the same key. If Orca made the task before the restart, the retry gets it back (`200`).
- **Between recording the ending and the delete:** the next start deletes `n/` (or, while `numbered` can't be written, empties it) and logs one line counting the reports and screenshots it deleted.
- **A database replaced:** the folders of reports the new database doesn't know are deleted at start, the same way, after their numbers are recorded, and new reports are numbered after them.
- **A folder the start can't read or delete:** logged without its path, and left; the next start tries again. It doesn't stop the service.

The start deletes the folder of every report that isn't `pending`, so a report's screenshots are on the NAS only while it waits. `TestScreenshotsGoToOrcaThenLeaveTheNAS`, `TestEveryEndingDeletesTheScreenshots` and `TestARestartAtEachStep` (`attachments_test.go`) check each of these.

### What the start does with what it finds

Nothing on disk stops the service from starting: only the database failing does. What can't be read or deleted is logged, without its path, and left for the next start. `disk_test.go` checks each row, including that a database started afresh afterwards still numbers after every old report.

| What | Missing | Empty | Garbled | Unreadable (mode 000) | The wrong type |
|---|---|---|---|---|---|
| The reports folder | made, with a new `numbered`, if the database has given any report a number; reports from an earlier build are decided with their files missing | nothing to do | — | logged at error; nothing in it is deleted or decided this start; new reports are answered `500 store_error` until it can be read | a file: as unreadable |
| `numbered` | numbered after the folders and the database, and written | damaged: logged at error, numbered after the folders and the database, and rewritten | the same, for anything but a whole number of at least 0 | the same; it is replaced whole, so the rewrite works | a folder: the same, but it can't be rewritten, so ended reports' folders above what it last held are kept, emptied, as the record of their numbers: no screenshot of theirs stays, at start or when a report ends (`TestARecordThatCantBeWrittenKeepsNoScreenshots`) |
| `.incoming-*`, `.numbered-*` | — | deleted | deleted | logged and left | a file or a folder: deleted |
| A pending report's folder `n/` | the report ends `failed` at its next try, with no request (its screenshots are lost) | the same | — | kept and counted; each try fails to read it and the report waits on its own backoff, without starting its 7 days | a file: as missing (the file is then deleted with the report) |
| An ended report's folder `n/` | nothing to do | deleted | — | logged and left | a file: not a report folder, so left |
| A pending report's screenshot | the report ends `failed`, with no request | changed: its SHA-256 no longer matches, so the same | the same | the report waits on its own backoff, as for a `5xx`, with no request | a folder: the same as unreadable |
| A screenshot of a report from an earlier build, at the start that decides it | left out, counted as "missing or unreadable on the mail service" | not a PNG or JPEG: left out and counted | the same | left out, counted as missing or unreadable | a folder: as unreadable |

Anything else in the reports folder, a name that isn't a report number or one of these, is not the service's and is left alone.

### Reports stored before screenshots went to Orca

A database from a build before migration 8 holds reports whose screenshots were kept on the NAS and served at `GET /v1/reports/{number}/screenshots/{n}`, an endpoint that is gone. Its reports folder has no `numbered`; the first start writes one from the folders and the database before it deletes anything. A report from that build is decided at the first start that can read the reports folder, and is never sent before then. At that start:

- **Pending, and Orca never recorded its key** (`first_tried_at` is 0: never tried, or tried only under answers Orca gives before it reads the key, such as a wrong key's `401`): a new body is safe, so it is sent like a new report. Its PNG and JPEG screenshots that Orca takes, the first 5, are fixed with their SHA-256, and its task's screenshot lines, which named the old address, are replaced with this build's ("Screenshots: 2, attached to this task." and the left-out counts; a HEIC is "not a PNG or JPEG"). The earlier build's own count of attachments its intake didn't store, recorded nowhere else, is kept, as "N attachments left out by the earlier build: not PNG, JPEG or HEIC, or over 10 MiB." A file that is gone or can't be read is left out, counted as "missing or unreadable on the mail service", and logged without its path; it doesn't stop the start. Nothing else in its task changes.
- **Pending, and Orca may have recorded its key** (its 7 days started: a try that had no answer, a `5xx`, a `409` and so on): Orca may hold its key with the body it was tried with, its task part alone, and any other body would be refused with `422`. So it keeps that body and is sent without attachments. Its boundary is new, given by migration 8, which Orca's fingerprint doesn't include. Its task text still names the old address. Its screenshots are deleted once it ends, like any report's.
- **Sent, failed or expired:** its screenshots are deleted at that start.

What that build stored for each report, and what becomes of it:

| Stored by the earlier build | Kept? |
|---|---|
| Number, Bugger id, when it arrived | kept |
| The task body: title, report number, arrival time, the data notice, typed text, device details | kept as stored, except the screenshot lines of a report decided at this start: its old address line is replaced, and its count of attachments not stored is kept in the new lines |
| The screenshots' types (`screenshots`) | kept; for a decided report, replaced by the types of those it sends |
| Where sending stands: state, Orca's task id, tries, when its 7 days started, when it is next due | kept; the sender carries on from them |
| The screenshot files | sent with a decided report, then deleted; for any other report, deleted once it ends |
| Its multipart boundary | none stored; migration 8 gives each report one, which Orca's fingerprint doesn't include |

### Logs

The intake logs each report's number, how many screenshots it kept, whether it kept the app log, how many attachments it left out, the attachments' total bytes and the typed text's length in characters. The sender logs the number, the task's display id, the try count, Orca's status and error code, and how many screenshots it deleted. A start logs how many reports' screenshots it deleted, and how many screenshots that was. None logs the typed text, the device details, the API key, a file name, or any of a screenshot's bytes.

## Shutdown

On SIGTERM or SIGINT the change feed and the snooze scheduler stop at once (a snooze cut off mid-return finishes on the next start), and the service stops accepting connections, gives in-flight requests up to `PILLAR_SHUTDOWN_TIMEOUT` to finish, logs `stopped` and exits 0. A second signal during that wait kills it at once.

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

[`api/openapi.yaml`](../api/openapi.yaml) is the definition of the endpoints the app calls, every one below except Bugger's report routes: their paths, methods, JSON bodies, statuses and refusal reasons (decision 0036). This section explains what each one does. To change an endpoint, change the document first, then regenerate and update the handlers:

- `nix shell nixpkgs#go -c scripts/generate-api` rewrites the generated Go in `service/internal/server/`: `models.gen.go`, every schema and parameter in the document, and `server.gen.go`, the `ServerInterface` the handlers implement and the routes that call it. oapi-codegen's settings are in `api/go/`. Commit what it writes; never edit a `.gen.go` file by hand.
- The same run rewrites the app's client in `ios/Modules/Sources/PillarService/Generated/`, by swift-openapi-generator with the settings in `api/swift/`, and the `generated.sha256` beside it (decision 0040). That side needs a Mac with Xcode; `scripts/generate-api go` regenerates the service's side alone.
- `scripts/generate-api --check` generates into a scratch folder and fails, naming each stale file, when the committed code differs. `scripts/test-service` runs it for the service's side (`--check go`), and runs the document's own tests in `api/`, which check it lists every endpoint here with its statuses. `scripts/test-ios` runs `scripts/generate-api --check-hashes`, which compares the app's side with its hashes without building the generator.
- Every endpoint below except Bugger's report routes is served through `ServerInterface`; no handler registers its own route for them. A test sends a request to each path and method in the document and fails on the mux's own 404 or 405.
- `since` and `return_at` carry `x-go-type: string` in the document, so the generated Go hands them to the handlers as text and the handlers parse them, refusing a bad one as `bad_since` or `bad_return_at`. Other generators ignore the extension and see an RFC 3339 `date-time`.

### `GET /healthz`

Answers 200 with:

```json
{"status": "ok", "version": "dev", "uptime_seconds": 42}
```

- `version`: the `VERSION` build argument the image was built with. The image workflow passes `sha-<commit>` (the full commit SHA). An image published from `main` reports `sha-<the commit on main>` it was built from. A pull request's build is not published, and its `github.sha` is the test merge commit GitHub makes for the pull request, not the pull request's head, so that image carries the test merge commit's SHA. A plain `docker build` reports `dev`.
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

### `PUT /v1/devices/{id}`

Registers the phone's APNs device token with this service, so it gets pushes. This is not Apple's developer device registration, which nothing here does. `{id}` is the app's own id for its install, such as a UUID: 1 to 64 letters, digits, `-` or `_`. The body is JSON:

```json
{"token": "<APNs device token, hex>", "environment": "sandbox"}
```

`environment` is `sandbox` for a development build and `production` for TestFlight and the App Store. The token is stored lower-cased. Registering the id again replaces its token and environment; a token registered under another id moves to this one, so one phone is pushed to once. Answers 204.

### `DELETE /v1/devices/{id}`

Removes a device, so it gets no more pushes. Answers 204, whether or not it was registered.

### `POST /v1/mute`

"Less like this" (FR-8): mutes a sender, through the rules' `MuteSender`, so their later mail never alerts.

```json
{"sender": "Pat Example <pat@example.com>"}
```

`sender` is a bare address or a `From` value, up to 512 characters. Answers 204. The address is never logged.

### `GET /v1/notified`

The weekly list (FR-9): every message that alerted, oldest first, as ids, levels, reason codes and times only.

```json
{"since": "2026-12-01T12:00:00Z", "notified": [{"message_id": "18c0ffee", "level": "time_sensitive", "reason": "vip", "at": "2026-12-05T09:30:00Z"}]}
```

`?since=` takes an RFC 3339 time. Without it, empty, or earlier than a week ago, the list starts a week ago, since older records are pruned. Given more than once, the first is read.

### `PUT /v1/snoozes/{threadId}`

Snoozes a thread until a time (FR-11, FR-12). `{threadId}` is a Gmail thread id: 1 to 64 letters, digits, `-` or `_`. The body is JSON, at most 1 KiB:

```json
{"return_at": "2026-12-09T08:30:00+01:00"}
```

`return_at` is an RFC 3339 time with an offset (`Z` or `+hh:mm`); fractions of a second are dropped. A time in the past is taken, and the thread returns at once: the app's outbox may deliver a request late, and refusing it would leave the thread out of the inbox. A repeat of the same thread and time changes nothing, even after the snooze has returned (for 7 days); a new time replaces the old. Answers 204. The scheduler then confirms the snooze in Gmail; the endpoint doesn't wait for it, so a Gmail outage never refuses a snooze.

### `DELETE /v1/snoozes/{threadId}`

Cancels a thread's snooze, so it doesn't return or alert, and has the scheduler put the thread back in the inbox if it carries `Snoozed` (FR-15; [Snooze](#snooze)). The app normally did that already. Answers 204, whether or not the thread was snoozed: a thread with no snooze is put back too if it carries the label.

### `GET /v1/snoozes`

The snoozes still to return, soonest first, as thread ids and return times in UTC (FR-15). A thread whose return Gmail has accepted is no longer listed.

```json
{"snoozes": [{"thread_id": "18c0ffee", "return_at": "2026-12-09T07:30:00Z"}]}
```

### `POST /v1/reports`

Takes one Bugger report, in the format under [The request Bugger sends](#the-request-bugger-sends). Answers `201` with the report's number, how many screenshots were kept to send to Orca and how many attachments were left out:

```json
{"number": 12, "screenshots": 2, "skipped": 0}
```

A report already stored is answered `200` with its number and zero counts. Refusals, as `{"error": "<reason>"}`:

| Status | `error` | Why |
|---|---|---|
| 400 | `report_first` | The first part isn't `report`. |
| 400 | `bad_report` | The report JSON doesn't parse, or its `id`, `createdAt` or text is malformed or over its cap. |
| 400 | `unexpected_part`, `too_many_attachments` | A part other than `report` or `attachment`, or more than 100 attachments. |
| 400 | `bad_multipart` | The body isn't well-formed multipart, ends early, or didn't arrive within 2 minutes. |
| 403 | `client_header_required` | No `X-Pillar-Client: bugger` header. |
| 403 | `cross_site` | An `Origin` header, or `Sec-Fetch-Site` other than `none`: a browser. Also every `OPTIONS` preflight, which gets no CORS headers. |
| 413 | `body_too_large` | Over 64 MiB. |
| 415 | `multipart_required` | The `Content-Type` isn't `multipart/form-data` with a boundary. |
| 429 | `busy`, `too_many_reports` | Two uploads are already running, or 60 reports were stored in the last hour. |
| 500 | `store_error` | The database or the reports folder failed; the cause is logged. |
| 507 | `storage_full` | The reports folder holds 2 GiB of screenshots or 1,000 reports waiting to be sent. |

**No authentication**, as for every endpoint in this goal: the boundary is the tailnet (FOUNDING.md, D15). A multipart `POST` needs no CORS preflight, so the client header and the `Origin` and `Sec-Fetch-Site` checks (under [The request Bugger sends](#the-request-bugger-sends)) are what keep a web page in a tailnet browser from posting one.

### Refusals

The device, mute, notified-list and snooze endpoints share these refusals, as `{"error": "<reason>"}`:

| Status | `error` | Why |
|---|---|---|
| 400 | `bad_request` | Not one JSON object with only the documented fields. |
| 400 | `bad_device_id`, `bad_token`, `bad_environment`, `bad_sender`, `bad_since`, `bad_thread_id`, `bad_return_at` | That field is malformed. A token must be 64 to 200 hex digits, an even count. |
| 413 | `body_too_large` | The body is over 4 KiB (1 KiB for a snooze). |
| 415 | `json_required` | A body's `Content-Type` isn't `application/json`. |
| 500 | `store_error` | The database failed; the cause is logged. |
| 503 | `not_configured` | The endpoints weren't wired (tests only). |

**No authentication.** As for sign-in, the boundary is the tailnet (FOUNDING.md, D15): anyone who can reach the service can register a device, which would then get ids and levels but never mail, mute a sender, read the notified list, or snooze, cancel or list snoozes by thread id. A snooze from someone else could take a thread out of the inbox until its time; it can't read or delete mail. Requiring JSON keeps a web page in a tailnet browser from posting cross-site, and `PUT` and `DELETE` need a CORS preflight the service never answers.

## Egress allow list

Every outbound HTTP client in the service comes from `egress.NewClient()` in `service/internal/egress`. Its transport refuses, before any connection opens, a request that isn't `https` or whose host isn't one of these exactly:

| Host | Why |
|---|---|
| `oauth2.googleapis.com` | Google token exchange and refresh. |
| `openidconnect.googleapis.com` | Checking which Google account signed in. |
| `gmail.googleapis.com` | The Gmail API. |
| `api.push.apple.com` | APNs, production. |
| `api.sandbox.push.apple.com` | APNs, development builds. |
| `orca-api.fly.dev` | Orca's task-intake API, for Bugger reports and their screenshots. |

The client also:

- refuses every redirect, so a listed host can't send it somewhere else;
- ignores `HTTPS_PROXY` and the other proxy variables, since a proxy would see every destination;
- times out each request after 30 seconds, apart from the Orca client's, which `egress.NewClientTimeout` gives the time its largest upload needs (see [Delivery](#delivery-at-most-one-task-per-report));
- negotiates HTTP/2 over TLS, as the default transport it copies does (`ForceAttemptHTTP2`), which APNs requires. A test checks this against an HTTP/2-only server.

A test parses every other non-test file in `service/` and fails if one makes its own `http.Client` or `http.Transport` value (a literal, `new`, or a non-pointer variable or field), uses `http.DefaultClient`, `http.Get` and the like, dials or opens a packet socket with `net` or `crypto/tls`, under any import name, or imports a package that dials for itself (`net/smtp`, `net/rpc`, `net/rpc/jsonrpc`, `log/syslog`, `net/http/httputil`). It checks names, not types, so it is a tripwire rather than proof. Changing the list needs Kyle's approval (FOUNDING.md, "Asks Kyle first"); update this table and the test in `egress_test.go` with it.
