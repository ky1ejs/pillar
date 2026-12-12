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

A value that doesn't parse stops the service at start with an error naming the variable.

## Logs

The service writes one JSON object per line to standard output, through `log/slog`. Logs never carry mail content: no sender, recipient, subject, snippet or body. Log message ids and counts only.

## Database

One SQLite file at `PILLAR_DB_PATH` (`service/internal/store`). The service applies any migrations the file lacks when it starts, and refuses to start on a file a newer build has migrated. A feature adds its tables by appending a migration; shipped migrations never change. Tables so far:

- `kv`: key-value settings. `gmail.history_id` is the last Gmail history id the change feed fully handled.
- `feed_emitted`: message ids the change feed has handed on in the past 7 days, so none is handed on twice.

## Change feed

`service/internal/feed` polls Gmail every `PILLAR_POLL_INTERVAL`:

1. With no stored history id, it stores the mailbox's current one and hands on nothing, so a first start never replays old mail.
2. Otherwise it pages through `history.list` (message additions only) from the stored id.
3. For each message added with the `INBOX` label, and not handed on before, it reads the message's metadata (`From`, `To`, `Cc`, `Subject`, `Date`, `List-Id` and the label ids; never a body) and, if it is still in the inbox, hands it on.
4. Only after every message is handled does it store the new history id. A failed handler stops the poll; the next one offers that message again.

A 404 from `history.list` means the stored id is older than Gmail keeps: the feed stores the current id and hands on nothing from the gap. A network error, a 429, a 5xx or a rate-limit 403 waits 5 seconds, doubling to at most 5 minutes, before the next try. Until the Google sign-in exists the feed has no token and waits.

The Gmail client (`service/internal/gmail`) takes its access token from a `token.Source` (`service/internal/token`), and makes only these calls, all within `gmail.modify`: `users.getProfile`, `history.list`, `messages.get` with `format=metadata`, `messages.modify`, `threads.modify`, `labels.list` and `labels.create`. Tests run it against the fake Gmail in `service/internal/gmail/gmailtest`.

## Shutdown

On SIGTERM or SIGINT the service stops accepting connections, gives in-flight requests up to `PILLAR_SHUTDOWN_TIMEOUT` to finish, logs `stopped` and exits 0. A second signal during that wait kills it at once.

## Endpoints

### `GET /healthz`

Answers 200 with:

```json
{"status": "ok", "version": "dev", "uptime_seconds": 42}
```

- `version`: the `VERSION` build argument the image was built with. CI passes none yet, so images it publishes report `dev`.
- `uptime_seconds`: whole seconds since the process started.

Any other method gets 405. It needs no authentication and reveals nothing about mail.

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
