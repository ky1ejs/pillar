# Mail service

`service/` is Pillar's mail service, a Go module (`github.com/ky1ejs/pillar/service`) that runs in Docker on the NAS. It will decide notifications and run snooze (FOUNDING.md). This page lists its settings, its endpoints and where it may connect. Each change to the service that adds a setting, an endpoint or an outbound host documents it here.

## Build and test

- `nix shell nixpkgs#go -c scripts/test-service` builds, vets and runs `go test -race ./...`. CI's `test-service` job runs the same script, with the Go release that `service/go.mod`'s `toolchain` line names.
- `docker build service` builds the image: a static binary on `gcr.io/distroless/static-debian13:nonroot`, with no shell, run as the non-root user `nonroot`. Pass `--build-arg VERSION=<version>` to set the version `/healthz` reports; it is `dev` otherwise.
- Base images are pinned by digest. Dependabot proposes bumps for them and for Go modules each week.
- Standard library only, unless a task names a dependency (FOUNDING.md, "Asks Kyle first").

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `PILLAR_LISTEN_ADDR` | `:8080` | The `host:port` the HTTP server listens on. |
| `PILLAR_LOG_LEVEL` | `info` | The lowest level logged: `debug`, `info`, `warn` or `error`. |
| `PILLAR_SHUTDOWN_TIMEOUT` | `10s` | How long in-flight requests get to finish after SIGTERM, as a Go duration. |

A value that doesn't parse stops the service at start with an error naming the variable.

## Logs

The service writes one JSON object per line to standard output, through `log/slog`. Logs never carry mail content: no sender, recipient, subject, snippet or body. Log message ids and counts only.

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
