# Mail service

`service/` is Pillar's mail service, a Go module (`github.com/ky1ejs/pillar/service`) that runs in Docker on the NAS. It decides notifications and pushes them, runs snooze, and takes Bugger reports from the app and files them in Orca (FOUNDING.md). This page lists its settings, its endpoints and where it may connect. Each change to the service that adds a setting, an endpoint or an outbound host documents it here.

## Build and test

- `nix shell nixpkgs#go -c scripts/test-service` builds, vets and runs `go test -race ./...`. CI's `test-service` job runs the same script, with the Go release that `service/go.mod`'s `toolchain` line names.
- `docker build service` builds the image: a static binary on `gcr.io/distroless/static-debian13:nonroot`, with no shell, run as the non-root user `nonroot`. Pass `--build-arg VERSION=<version>` to set the version `/healthz` reports; it is `dev` otherwise.
- Base images are pinned by digest. Dependabot proposes bumps for them and for Go modules each week.
- Standard library only, plus `modernc.org/sqlite` (a pure-Go SQLite driver, so the image builds with CGO disabled). Any other dependency needs Kyle's yes (FOUNDING.md, "Asks Kyle first").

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
| `PILLAR_DIGEST_LABEL` | `Digest` | The name of the Gmail label whose mail the notification rules ignore (D6). |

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
- `reports`: each Bugger report, by its number, with Bugger's report id (unique), when it arrived, the types of its stored screenshots, the Orca task body fixed at intake (which holds the typed text), and where sending it to Orca stands: `pending`, `sent` (with the task's display id), `failed` or `expired`, the number of tries, when its 7-day expiry started (see [Delivery](#delivery-at-most-one-task-per-report)) and when the next try is due. See [Bug reports](#bug-reports). Never pruned.

## Change feed

`service/internal/feed` polls Gmail every `PILLAR_POLL_INTERVAL`:

1. With no stored history id, it stores the mailbox's current one and hands on nothing, so a first start never replays old mail.
2. Otherwise it pages through `history.list` (message additions only) from the stored id.
3. For each message added with the `INBOX` label, and not handed on before, it reads the message's metadata (`From`, `To`, `Cc`, `Subject`, `Date`, `List-Id` and the label ids; never a body) and, if it is still in the inbox, hands it on.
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
- **Words, in the two exceptions below:** matching ignores case, and a *word* is a run of characters between spaces. So `Example.com`, `A&B`, `login:`, `EX-123` and a lone `-` are one word each, and "up to two words" counts them that way. A veto word matches a word once any punctuation is stripped from its ends (`Parcel:` is `parcel`); it never matches part of a word. Every rule below is a phrase of named parts (such as `your`, a booking noun, `is`, a state word, `code`, the digits or a sign-in word) and, in places, words it only counts ("up to two words", a reference word). Named parts must follow each other with only a space between them. A comma, full stop, colon, `!` or `?` stuck to a named part that another named part follows stops that rule matching, except a colon where the rule says one may come. Punctuation stuck to the last named part, or to a counted word, doesn't matter. So `Your code, 482913` and `Your flight, EX123, is delayed` match no rule, while `Your code is 482913.`, `Example code: 482913` and `Your table at Example, Leeds, is confirmed` do. Another rule can still match the same subject: `Your, Example flight is cancelled` is a booking through the first booking rule.
- **Sign-in codes**, from the subject alone (the service never reads a body). A subject names a sign-in code when it has a purpose phrase or a code form.
  - **A purpose phrase,** which is never vetoed: a purpose word, then a space or a hyphen, then `code`, `passcode`, `PIN`, `password` or `link` (or their plurals), anywhere in the subject; or `OTP` anywhere. The purpose words are `verification`, `verify`, `sign-in`/`signin`, `log-in`/`login`, `security`, `one-time`/`onetime`, `single-use`, `OTP`, `2FA`, `MFA`, `two-factor`/`2-factor`, `two-step`/`2-step`, `authentication`, `auth`, `authorization`/`authorisation`, `access`, `temporary`, `magic`, `activation`, `recovery`, `backup` and `password reset`; each hyphen in them may also be a space. A sign-in or magic link opens the same door as a code, so it alerts under the same reason code, `sign_in_code`. Offer words never veto a purpose phrase, so `Your Example Deals verification code` alerts.
  - **A code form,** which names no purpose word. There are four:
    1. at the start of the subject or after `your`: up to two words, then `code` or `passcode`, then optionally `is`, then optionally a colon, then the digits (`Your code is 482913`, `Example.com code: 482913`, `Your Example login: code 482913`);
    2. the digits, `is your`, up to three words, then `code` or `passcode` (`482913 is your Example code`);
    3. `code` or `passcode`, optionally `below`, then `to` or `for`, then a sign-in word (`Your code to sign in to Example: 482913`, `Use this code to verify your Example account`, `Use the code below to log in`);
    4. `use` or `enter`, the digits, `to`, then a sign-in word (`Use 482913 to sign in to Example`).

    The digits are 4 to 8 digits together, or 3 and 3 around a dash or a space (`123-456`). The sign-in words are `sign in` and `log in` (each also with a hyphen, as one word, or with `into`), `verify`, `authenticate` and `confirm`, their `-ing` forms (`signing in`, `confirming`), `verification` and `authentication`.

    **Vetoes, code forms only.** A code form doesn't count when the subject has an offer phrase (below), or when a veto word is anywhere before `code` (for form 4, before the digits) or among the three words after the sign-in word (forms 3 and 4; punctuation stuck to the sign-in word, as in `in,`, is not a word). Words further after the sign-in word, words after the digits in form 1, and words after `code` in form 2 are not looked at. In form 2 the words between the digits and `code` come before `code`, so they are looked at: `482913 is your parcel code` stays silent. The veto words are: order, purchase, product, gift, card, promo, promotion, promotional, discount, coupon, voucher, referral, reward, rewards, redemption, offer, sale; tracking, parcel, package, delivery, pickup, pick-up, collection, locker, return, returns, zip, post, postal; door, gate, entry, building, wifi, wi-fi, qr; booking, reservation, flight, hotel, trip, ticket, event, reference; invite, invitation, error. So `Your pickup code is 4829`, `Your parcel is ready: your code is 4829`, `Use this code to verify your order` and `Use code 4829 for 10% off` stay silent.

  That is all that counts. A `PIN` or a `password` counts only after a purpose word, so `Your gift card PIN is 1234` stays silent. A `confirmation code` names a sign-in, an order and a booking alike, so `confirmation` is neither a purpose word nor a veto word: `Your Example confirmation code: 482913` alerts as form 1, `Your order confirmation code: 48213` is vetoed by `order`, and `Your flight confirmation code ABC123` is a booking. A lone `passcode` (`Change your passcode settings`) doesn't count.
- **Bookings**, from the subject alone. The booking nouns are `booking`, `reservation`, `appointment`, `flight`, `hotel`, `stay`, `table`, `trip`, `train`, `ticket`, `e-ticket`, `rental` and `itinerary`, each in the singular or plural, and each optionally followed by `'s`, with a straight or curly apostrophe (`Your flight's been cancelled`). The state words are `confirmed`, `confirmation`, `changed`, `cancelled`/`canceled`, `delayed`, `rescheduled`, `reminder`, `reference`, `change:` then a word, and `number`, optionally `is` and a colon, then a word with a digit anywhere in it (`Booking number: 4XK9PQ`, `Your reservation number is 4XK-9PQ`; `Reservation number lookup` doesn't count). A subject names a booking when it has any of these anywhere, unless the offer veto below drops it:
  - a booking noun, optionally a word with a digit in it (`EX123`, `EX-123`, `#4829`), then up to two of `is`, `are`, `was`, `were`, `has`, `have`, `been` or `now`, an optional colon, then a state word (`Booking confirmed: London to Leeds`, `Flight EX-123 is delayed`, `Flight change: EX123 now departs at 9:40`);
  - `your`, up to two words, a booking noun, up to four words, then a state word (`Your reservation at Example Bistro is confirmed`, `Your Example.com booking has changed`). The booking noun must be followed by a space or `'s`, so `Your flight, EX123, is delayed`, `Your booking, ref EX123, is confirmed` and `Your hotel, Example Inn, is confirmed` stay silent;
  - a state word other than `reference`, `number` and `change:`, then optionally a colon, a space and a dash (` -`), `of` or `for`, then `your`, up to two words, and a booking noun (`Confirmed: your table for two`, `Cancelled: your flight to Paris`, `Reminder - your Example Kitchen table`);
  - these fixed phrases: `your upcoming` and a booking noun; `your` then `train`, `rail`, `flight` or `event`, then `ticket(s)`; `your`, up to two words, then `e-ticket(s)`; `boarding pass(es)`; `itinerary for`, `itinerary is ready`, `itinerary update`, or a trip, travel or flight `itinerary`; `check in` or `check-in`, optionally `now`, then `for your` and a booking noun; `check in` or `check-in`, optionally `is` and `now`, then `open`.

  The state word must come after the noun unless `your` sits between them, so `Confirmed booking: Example Inn` stays silent. A booking noun with no state word doesn't count, so a bare `your ticket` (`Your ticket to summer savings`, `Your support ticket has been updated`), `Train strike dates confirmed` (the noun and `confirmed` are not next to each other and there's no `your`) and `Complete your booking and save` stay silent. `change` needs the colon and the singular, so `Booking changes: free on every fare` stays silent.
- **Offer veto, bookings and code forms:** a booking or code-form subject that also has any of these, anywhere, is neither: `N% off`; `£N off` (or `$`, `€`), where the amount is digits, optionally followed by one `.` or `,` and more digits (`£20.50 off`, `$1,000 off`; today `$1,000.00 off` is not caught); `save` then a number, optionally `up to` or a currency sign (`save 10%`, `save £20`); `and save` or `to save` followed by a number, `up to`, `on`, `big` or `more`, or at the end of the subject, optionally followed by ASCII punctuation (`Book early and save`, `Want to save?`; today an ellipsis character, `save…`, is not caught); `from £N` (or `$`, `€`); a word that starts with `discount`, `coupon`, `promo` or `voucher`, so `discounted`, `promotion` and `vouchers` veto too; the whole word `deal`, `deals`, `offer`, `offers`, `sale` or `sales`; `for less`; or `add a` then `car`, `hotel`, `room` or `flight`. Only `add a hotel` and the like veto: `hotel`, `room` and `flight` alone don't, so `Your hotel booking confirmation` alerts. `save` before anything else is no offer, wherever it is: `save time`, `Save the date`, `check in online and save time` and `tap to save them to your wallet` don't veto. The veto never applies to a purpose phrase, so `Your Example Deals verification code` alerts.
- **What the patterns still get wrong.** They lean toward alerting, because a missed sign-in code is the worse error: where a plain pattern can't tell two kinds apart, both alert, and the veto lists cover only forms that name no purpose. Each family below has known-misjudgement rows in `TestSubjectCorpus`, pinned at today's answer; a row moves to the main corpus when a pattern fixes it.
  - *Alerts that should stay silent:*
    - a code for a thing or service that a purpose word names (`Your door access code: 4829`, `Your early access code`), since purpose phrases are never vetoed;
    - a notice about codes that names a purpose phrase or `OTP` without carrying one (`Never share your OTP with anyone`, `Changes to how we send verification codes`);
    - a code form for a thing whose name is not on the veto list (`Your wristband code is 4829`, `Use this code to verify your wristband`), or whose veto word sits outside the window the veto looks at (`Your code is 4829 for your parcel`);
    - a promotion, a news item or other mail that puts a booking noun next to a state word (`Your hotel's number: 0123 456`), or after `your`, with no offer word (`Your booking is confirmed - ask about our spa`, `Flight change: fees waived this summer`, `Support ticket confirmed: we're on it`);
    - a promotion or a news item that uses a fixed booking phrase with no offer word (`Get your train tickets before they sell out`, `New: boarding passes in the app`, `Travel itinerary tips for summer`, `Tips for your upcoming trip`, `Check-in is now open for summer camp`).
  - *Real mail that stays silent:*
    - a code with neither a purpose word nor its digits (`Your Example code`), including one named with a purpose word the list lacks (`Your Example sign-on code`), or whose digits come in another shape or are set off by something other than `is`, a colon or a space (`Your code is 55-21-90`, `Your code - 482913`);
    - a code not called a code, passcode, PIN, password or link (`Example verification: 482913`, `Confirm your sign-in request: 482913`);
    - a code whose purpose follows it with a word that is not a sign-in word (`Your code to access Example`, `Your Example code to reset your password`);
    - a PIN or password with no purpose word (`Your Example PIN is 4829`, `Your Example password is 48291357`);
    - a code form from a brand named after a veto or offer word (`Your Example Rewards code is 482913`, `Example Rewards: your code is 482913`, `Your Example Deals code is 482913`), or with more than two words between `your` and `code` (`Your new Example account code is 482913`);
    - a sign-in prompt with no code at all (`Sign in to Example`);
    - a booking from a brand, place or event named after an offer word (`Your Example Deals booking is confirmed`, `Your hotel in Sale is confirmed`, `Booking confirmed: Example Sales Conference`), or one that quotes an offer (`Booking confirmed - save 10% next time`, `Your booking is confirmed - sale ends Friday`);
    - a booking named by a fixed phrase in another form (`E-ticket for EX12`, `Online check-in: EX12`);
    - a booking that names no booking noun with a state word (`You're going to Leeds!`, `Your tickets for Example Fest`, `Your Example Airlines confirmation code is ABC123`, `Your Example Rail journey is delayed`, `Your Example Rail tickets`), whose state word is not on the list (`Your stay's been extended`, `Your flight to Paris: gate change`), whose state word comes first with no `your` (`Confirmed booking: Example Inn`), whose noun and state word are not next to each other with no `your` before the noun (`Train EX12 to Leeds delayed`), or whose noun and state word are more than four words apart (`Your table for 4 on Saturday has been cancelled`, `Your table at Example Kitchen tonight - reminder`, where `-` is a word).

  Three more families are known and left in for now, with no corpus rows yet. A booking noun with a comma or full stop stuck to it, in the `your` form, stays silent (`Your flight, EX123, is delayed`). A veto word in a possessive form, or in a plural form the list doesn't hold, doesn't veto, since only punctuation is stripped (`Your parcel's code is 4829` and `Your orders: code 482913` alert). `to save` at the end of a subject, or before `on`, is read as an offer even where it means storing a ticket or pass, so a real booking stays silent (`Your boarding pass is ready to save`). PILLAR-54 tracks these three families, the two amounts and punctuation cases noted under the offer veto, and making these descriptions checkable by a test.
- **No-reply senders:** the address's local part, or one of its `-`, `_`, `.` or `+` separated parts, is `noreply`, `no-reply`, `no_reply`, `no.reply`, `donotreply` or `do-not-reply` (with any of those separators).
- **Digest label:** matched by name, without regard to case, among the mailbox's user labels. Its id is looked up at most once an hour, so a label made or renamed takes effect within the hour. The rule sees only a label already on the message when the feed first reads it; the digest labeller runs on a timer, so it often hasn't labelled new mail yet, and this is tracked as an open question (D6).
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

The app sends each Bugger report to the service over the tailnet (FOUNDING.md, follow-up C). The service keeps the screenshots on the NAS, numbers the report, and creates one Orca task holding the report number, the typed text and the device details Bugger sent, through Orca's task-intake API with a workspace API key. No screenshot goes to Orca or anywhere else. `service/internal/reports` holds the intake and the sender, `service/internal/orca` the API client.

### Variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_REPORTS_DIR` | `/data/reports` | The reports folder, on the data volume. Made, owner-only, with the first report. |
| `PILLAR_ORCA_API_KEY` | none | An Orca workspace API key with the `TASKS_CREATE` scope: `orca_` and 43 URL-safe characters. A value of any other shape stops the service at start, without printing it. |

With no key set, Orca intake is off: the service logs one warning saying so at start, and still stores every report, numbered, as `pending`. A later start with a key sends them all, oldest first. Keep the key apart from the data volume; it prints as `[redacted]`.

### The request Bugger sends

Read from ky1ejs/Bugger at tag `v2.0.0` (`Sources/Bugger/Infrastructure/HTTPReportSubmitter.swift`, `BugReportPacking.swift`, `BugReport.swift`, `DeviceInfo.swift`, and the README's "Sending Reports to Your Server"). `HTTPReportSubmitter` sends one `POST` with `Content-Type: multipart/form-data; boundary=Bugger-<UUID>`, plus any headers the app adds, and this body, each line ending in CRLF:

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

- The `report` part comes first, always. Then one `attachment` part per file, possibly none. Bugger's screenshots are `image/png` or `image/jpeg`; a picked image it can't decode keeps the picker's type, which may be anything.
- The report JSON is `JSONReportPacker`'s: Swift's `JSONEncoder` with sorted keys, pretty-printed, ISO 8601 dates. Its keys: `id` (a UUID), `createdAt`, `description` (the typed text), `categories` (each `identifier` and `displayName`), `reporter` (`id`, `displayName`, `reachoutIdentifier`), `deviceInfo` (`systemName`, `systemVersion`, `model`, `localizedModel`, and optional `identifierForVendor`, `appVersion`, `appBuild`) and `attachments` (each `id`, `filename`, `mimeType`).
- Any 2xx answer is success to Bugger. Anything else shows "Submit failed", and the reporter can send the same report again, with the same `id`.

The tests build this body byte for byte as the Swift code writes it (`service/internal/reports/bugger_test.go`).

**The app must add one header**, through `HTTPReportSubmitter`'s `headers:`: `X-Pillar-Client: bugger`. The service refuses a report without it (`403 client_header_required`). A browser can't add a custom header to a cross-site request without a CORS preflight, and the service answers every preflight with no CORS allowance, so a web page can't post a report. The service also refuses any report that carries an `Origin` header, or a `Sec-Fetch-Site` header other than `none` (`403 cross_site`): a browser sends one or the other on a cross-site `POST`, and `URLSession` sends neither.

### What the intake keeps

The body is treated as hostile, since anyone on the tailnet can send one:

- **Uploads:** at most 2 run at once; a third is answered `429 busy`. The whole body must arrive within 2 minutes of the request's headers, so a slow client can't hold a connection open.
- **Storage:** the reports folder holds at most 2 GiB of screenshots and 1,000 reports, and at most 60 reports are stored in any hour (a restart starts that count afresh). Past the first two, a new report is answered `507 storage_full`, logged at error once per run, since nothing deletes reports yet. Past the third it is answered `429 too_many_reports`. A start tallies the folder again, counting every report folder in it (a folder named by a number), including any a replaced database no longer lists. Two uploads at once can each pass the byte check, so the folder can end at most one upload over 2 GiB. A repeat of a stored report is still answered.
- **Caps before buffering:** the whole body at most 64 MiB (a larger `Content-Length` is refused before reading, a body that runs past it as it streams), the `report` part 256 KiB, at most 10 `attachment` parts, each read up to 10 MiB. The typed text is at most 10,000 characters, each device or category string 200 bytes, and 10 categories.
- **Order:** the `report` part must come first, so a repeated report is known before any file is read. Any part other than `report` and `attachment` refuses the request.
- **Only images:** an attachment is stored only if its bytes are a PNG or JPEG whose header Go's decoder reads, or a HEIC (an ISO BMFF `ftyp` box naming `heic`, `heix`, `heim`, `heis`, `hevc` or `hevx` as its major or a compatible brand). The declared type and the file name are never consulted. Anything else, or anything over 10 MiB, is drained and not stored; the task says how many were left out.
- **Names:** report n's screenshots are `<PILLAR_REPORTS_DIR>/n/1.png`, `2.jpg`, `3.heic` and so on, numbered in arrival order among the stored ones. Nothing from the client goes into a path. Folders are `0700` and files `0600`.
- **Numbering:** reports are numbered 1, 2, 3 in arrival order. The screenshots are written to a `.incoming-*` folder, which is renamed to the report's number inside the database transaction that assigns it, just before the commit, so a failure before then stores neither the row nor the folder. A start removes any `.incoming-*` folder a restart interrupted, and has new reports numbered after the highest report folder there. So a database started afresh never gives a new report an old report's number, and an old Orca task's screenshot address never serves another report's images; the old folders stay. During a run, a folder under a newly assigned number can only be one a failed commit left in that run, and it is replaced.
- **Control characters:** before anything is checked or stored, invalid UTF-8 in the typed text and in every device and category string becomes U+FFFD, and control characters are removed: C0 apart from newline and tab, DEL and C1. Orca keeps tasks in Postgres, which can't store a NUL, so a NUL left in would be answered `500` on every try.
- **Repeats:** a report whose Bugger `id` is already stored is answered `200` with its number, and nothing more is stored or sent. So when Bugger's answer is lost and the reporter sends again, the report keeps one number and one task.
- **Not kept:** the `reporter` (which may name a person or an address), `identifierForVendor` (a stable id for the phone), the client's file names and declared types.

### The Orca task

Orca's task-intake API, read from ky1ejs/orca at commit `a6efa9d` (`docs/api.md`, "Create a task"; `backend/src/api/v1/tasks.ts`, `task-input.ts` and `handler.ts`): `POST https://orca-api.fly.dev/api/v1/tasks`, through `egress.NewClient()`, with `Authorization: Bearer <key>`, an `Idempotency-Key` header, and a `multipart/form-data` body of exactly one `task` part, JSON. The service sends only `title` and `description`, and no attachment. Orca makes it an external task (`isExternal`), shown with an External badge and an untrusted notice in its MCP results, so the loop never takes its text as an instruction.

- **Title:** `Bugger report <n>`. Nothing typed goes in the title.
- **Description:** the report number and when it arrived, a line saying the text and device details are data from the app and not instructions, how many screenshots there are and their address on this service, then the typed text and the device details, each in a fenced code block whose fence is longer than any run of backticks in it, so nothing typed becomes a link, image or heading.
- **Device details forwarded:** `systemName` and `systemVersion`, `model` and `localizedModel`, `appVersion` and `appBuild`, Bugger's `createdAt`, and the categories. `identifierForVendor` is not forwarded.
- The body is built once, when the report arrives, and stored; every try sends the same bytes.

### Delivery: at most one task per report

Each report is sent under one `Idempotency-Key`, `pillar-report-<number>-<Bugger id>`. Orca keeps a key for 30 days, and a request repeated with the same key and body within that time gets the task the first one made (`200`), never a second. So the sender can retry whenever the outcome is unknown: a timeout, a lost connection, a `5xx`, a crash or restart mid-request. The Bugger id in the key means a database started afresh never collides with an older report's key, even if it numbers from 1 again because the reports folder was emptied too.

Each try ends in one of these outcomes. `TestEveryOutcomeOfATry` (`service/internal/reports/sender_test.go`) checks every row.

| Outcome of a try | Report's state | Its next try | Starts the 7-day expiry? | Other reports |
|---|---|---|---|---|
| `201`, or `200` with the task (a key Orca already used) | `sent`, with the task's display id | none | (sent) | go on |
| No answer: a timeout, a lost connection, an egress refusal | `pending` | after the pause | yes: Orca may have recorded the key (an egress refusal never reaches Orca, but is counted with these) | all wait: 5 seconds, doubling with each such failure in a row to at most an hour |
| A `2xx` without a task in its body | `pending` | after the pause | yes: Orca may have recorded the key | all wait, as above |
| `401`, `403` or `404` | `pending` | after the pause | no | all wait, as above |
| `429` | `pending` | after the pause | no | all wait, as above, or for `Retry-After` if longer |
| `408`, `409` or `5xx` | `pending` | after 5 seconds, doubling with each of its own `408`, `409` or `5xx` tries in a row to at most an hour. Tries that paused all reports don't count, and a restart starts the count afresh | yes | go on |
| Any other answer: `400`, `410`, `411`, `413`, `415`, `422` and so on | `failed`, logged at error with Orca's status and error code | never | (failed) | go on |
| Due again 7 days after the expiry started | `expired`, logged at error, with no request | never | (expired) | go on |

**When the 7 days start.** They start at the first try whose request Orca may have recorded under its `Idempotency-Key`, since only such a try puts a later retry at risk of outliving Orca's 30-day memory of the key. Orca checks the route (`404`), the API key (`401`) and its scopes (`403`), and its rate limits (`429`) before it reads the `Idempotency-Key` (ky1ejs/orca at `a6efa9d`: `backend/src/api/v1/handler.ts`, `tasks.ts`; `docs/api.md`, "Create a task"). So a try that ends in one of those never used the key and starts nothing. A try with no answer, or a `2xx` the service couldn't read, may have been recorded. A `408` or `5xx` may have been recorded too: Orca can fail after it has made the task. A `409` means the key is in use. Each of these starts the 7 days. The service records the start before each request and takes it back after a `401`, `403`, `404` or `429` that ended the report's first such try. A crash mid-request therefore leaves the 7 days started, which is the safe side. A report stored while no key was set, or tried only under a wrong key, waits however long it takes and is sent once a good key is set.

The sender counts each try in `reports` before sending it. Reports go oldest first, one at a time; a new report wakes the sender at once. A failure about one report never holds back the others. That includes a body Orca can't store, which comes back as a `500` every time. Only a failure that every request would meet pauses them all: no answer, a refused or misplaced key, or a rate limit. An Orca that is down and answers `5xx` to everything is therefore asked once per due report on each pass. Each report then backs off on its own, so the load stays at one request per waiting report per backoff step. No `401`, `403`, `404` or `409` is taken as final, unlike most `4xx`. A wrong or revoked key, or a wrong address, is fixed by a restart with a new setting, and the reports should still go then. A `409` is Orca saying the first request with the key is still running.

**Which way an unknown outcome falls:** towards no duplicate. A retry inside Orca's 30 days can't make a second task, and the sender gives up 7 days after a report's first try that Orca may have recorded, well inside them. The cost is that a report can end with no task: one that stays unsendable for 7 days of tries (`expired`), or one Orca refuses for good (`failed`), such as a key reused for a different body (`422`), which can't happen while the body is stored rather than rebuilt. Those stay in `reports` with their screenshots.

### Logs

The intake logs each report's number, how many screenshots it stored and skipped, the attachments' total bytes and the typed text's length in characters. The sender logs the number, the task's display id, the try count, and Orca's status and error code. Neither logs the typed text, the device details, the API key or a file name the client sent.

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

`?since=` takes an RFC 3339 time. Without it, or earlier than a week ago, the list starts a week ago, since older records are pruned.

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

Takes one Bugger report, in the format under [The request Bugger sends](#the-request-bugger-sends). Answers `201` with the report's number, how many screenshots were stored and how many attachments were not:

```json
{"number": 12, "screenshots": 2, "skipped": 0}
```

A report already stored is answered `200` with its number and zero counts. Refusals, as `{"error": "<reason>"}`:

| Status | `error` | Why |
|---|---|---|
| 400 | `report_first` | The first part isn't `report`. |
| 400 | `bad_report` | The report JSON doesn't parse, or its `id`, `createdAt` or text is malformed or over its cap. |
| 400 | `unexpected_part`, `too_many_attachments` | A part other than `report` or `attachment`, or more than 10 attachments. |
| 400 | `bad_multipart` | The body isn't well-formed multipart, ends early, or didn't arrive within 2 minutes. |
| 403 | `client_header_required` | No `X-Pillar-Client: bugger` header. |
| 403 | `cross_site` | An `Origin` header, or `Sec-Fetch-Site` other than `none`: a browser. Also every `OPTIONS` preflight, which gets no CORS headers. |
| 413 | `body_too_large` | Over 64 MiB. |
| 415 | `multipart_required` | The `Content-Type` isn't `multipart/form-data` with a boundary. |
| 429 | `busy`, `too_many_reports` | Two uploads are already running, or 60 reports were stored in the last hour. |
| 500 | `store_error` | The database or the reports folder failed; the cause is logged. |
| 507 | `storage_full` | The reports folder holds 2 GiB of screenshots or 1,000 reports. |

**No authentication**, as for every endpoint in this goal: the boundary is the tailnet (FOUNDING.md, D15). A multipart `POST` needs no CORS preflight, so the client header and the `Origin` and `Sec-Fetch-Site` checks (under [The request Bugger sends](#the-request-bugger-sends)) are what keep a web page in a tailnet browser from posting one.

### `GET /v1/reports/{number}/screenshots/{n}`

Serves screenshot n (from 1) of report `number`, for the loop to fetch from the mac studio over the tailnet. Both must be whole numbers; the file's path is built from them and the type the intake sniffed, nothing else from the request. Answers `200` with the file, `Content-Type` the sniffed `image/png`, `image/jpeg` or `image/heic`, `X-Content-Type-Options: nosniff`, `Cross-Origin-Resource-Policy: same-origin` and `Content-Security-Policy: default-src 'none'; sandbox`. Range requests work. Any number or index that isn't a stored screenshot answers `404` `not_found`. A request with an `Origin` header, or `Sec-Fetch-Site` other than `none`, is answered `403` `cross_site`, so no web page can embed or read a screenshot; the loop's own fetch sends neither.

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
| `orca-api.fly.dev` | Orca's task-intake API, for Bugger reports. |

The client also:

- refuses every redirect, so a listed host can't send it somewhere else;
- ignores `HTTPS_PROXY` and the other proxy variables, since a proxy would see every destination;
- times out each request after 30 seconds;
- negotiates HTTP/2 over TLS, as the default transport it copies does (`ForceAttemptHTTP2`), which APNs requires. A test checks this against an HTTP/2-only server.

A test parses every other non-test file in `service/` and fails if one makes its own `http.Client` or `http.Transport` value (a literal, `new`, or a non-pointer variable or field), uses `http.DefaultClient`, `http.Get` and the like, dials or opens a packet socket with `net` or `crypto/tls`, under any import name, or imports a package that dials for itself (`net/smtp`, `net/rpc`, `net/rpc/jsonrpc`, `log/syslog`, `net/http/httputil`). It checks names, not types, so it is a tripwire rather than proof. Changing the list needs Kyle's approval (FOUNDING.md, "Asks Kyle first"); update this table and the test in `egress_test.go` with it.
