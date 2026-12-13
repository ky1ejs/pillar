// Command pillar-service is Pillar's mail service: it decides notifications
// and pushes them, and runs snooze (FOUNDING.md). It reads its config,
// logs structured lines, serves its endpoints and shuts down cleanly on
// SIGTERM.
//
// `pillar-service check-config` runs the same checks the service runs on its
// settings at start, then exits: 0 when the service would start, 1 when it
// would refuse to. It opens no connection and no data (docs/service.md,
// "Checking the config").
//
// Logs never carry mail content: no sender, subject, body or address. Log ids
// and counts only.
package main

import (
	"context"
	"crypto/ecdsa"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/config"
	"github.com/ky1ejs/pillar/service/internal/egress"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/server"
	"github.com/ky1ejs/pillar/service/internal/store"
	"github.com/ky1ejs/pillar/service/internal/token"
)

// version is set at build time with -ldflags "-X main.version=...".
var version = "dev"

func main() {
	os.Exit(command(context.Background(), os.Args[1:], os.Getenv, os.Stdout, os.Stderr))
}

const usage = `usage: pillar-service [check-config]

With no command it runs the service. check-config checks the settings the
service reads at start, prints what is on, and exits 0 when the service
would start or 1 when it would refuse to.`

// command runs the command args name and returns the process's exit code:
// 0, 1 when the service or the check failed, 2 for a command it doesn't know.
func command(ctx context.Context, args []string, getenv func(string) string, stdout, stderr io.Writer) int {
	switch {
	case len(args) == 0:
		if err := run(ctx, getenv, stdout, nil); err != nil {
			fmt.Fprintln(stderr, "pillar-service:", err)
			return 1
		}
		return 0
	case len(args) == 1 && args[0] == "check-config":
		return checkConfig(getenv, stdout, stderr)
	case len(args) == 1 && (args[0] == "help" || args[0] == "-h" || args[0] == "--help"):
		fmt.Fprintln(stdout, usage)
		return 0
	default:
		fmt.Fprintln(stderr, usage)
		return 2
	}
}

// settings is everything the service checks before it opens a connection or
// its data: the environment's values, and the APNs key they name, read and
// parsed. run and check-config both get theirs from loadSettings, so the
// check refuses every setting start refuses before it listens. Only
// listening itself can find that PILLAR_LISTEN_ADDR's host doesn't resolve.
type settings struct {
	config.Config
	// apnsKey is the parsed APNs key, or nil when pushes are off.
	apnsKey *ecdsa.PrivateKey
}

func loadSettings(getenv func(string) string) (settings, error) {
	cfg, err := config.Load(getenv)
	if err != nil {
		return settings{}, err
	}
	s := settings{Config: cfg}
	if cfg.APNs != nil {
		if s.apnsKey, err = apns.LoadKey(cfg.APNs.KeyFile); err != nil {
			return settings{}, err
		}
	}
	return s, nil
}

// checkConfig is `pillar-service check-config`. On success it prints which
// of sign-in, pushes and Orca intake are on, and no value. An error from
// loadSettings names the variable; it quotes a refused value only for
// settings that aren't secret, and never the APNs key or its path.
func checkConfig(getenv func(string) string, stdout, stderr io.Writer) int {
	s, err := loadSettings(getenv)
	if err != nil {
		fmt.Fprintln(stderr, "pillar-service:", err)
		return 1
	}
	onOff := func(on bool) string {
		if on {
			return "on"
		}
		return "off"
	}
	fmt.Fprintf(stdout, "config ok: sign-in %s, pushes %s, Orca intake %s\n",
		onOff(s.Auth != nil), onOff(s.apnsKey != nil), onOff(s.OrcaAPIKey != ""))
	return 0
}

// run serves until ctx ends or the process gets SIGTERM or SIGINT, then
// lets in-flight requests finish. ready, if not nil, is called with the
// listening address once the server accepts connections.
func run(ctx context.Context, getenv func(string) string, logOut io.Writer, ready func(net.Addr)) error {
	ctx, stop := signal.NotifyContext(ctx, syscall.SIGTERM, os.Interrupt)
	defer stop()

	cfg, err := loadSettings(getenv)
	if err != nil {
		return err
	}
	log := slog.New(slog.NewJSONHandler(logOut, &slog.HandlerOptions{Level: cfg.LogLevel}))

	var opts []server.Option
	var tokens token.Source = token.None{}
	session, err := newSession(cfg.Auth, log)
	if err != nil {
		return err
	}
	if session != nil {
		opts = append(opts, server.WithAuth(session, log))
		tokens = session
	}

	st, err := store.Open(ctx, cfg.DBPath)
	if err != nil {
		return err
	}
	defer st.Close()
	pusher := newPusher(cfg.APNs, cfg.apnsKey, cfg.APNsTopic, log)
	// The change feed. While signed out it gets token.ErrSignedOut and waits
	// out each interval. Each new message goes to the notification rules,
	// then to APNs.
	gm := gmail.New(egress.NewClient(), gmail.BaseURL, tokens)
	fd, rl, nt := newPipeline(gm, st, pusher, tokens, cfg.Config, log)
	if err := nt.Recover(ctx); err != nil {
		return err
	}
	sc := newScheduler(gm, st, nt, tokens, log)
	opts = append(opts, server.WithPushes(st, rl, log), server.WithSnoozes(sc, log))
	// The feed and the snooze scheduler run until shutdown. The scheduler's
	// first step returns every overdue snooze (FR-13).
	bgCtx, stopBg := context.WithCancel(ctx)
	feedDone, snoozeDone := make(chan struct{}), make(chan struct{})
	go func() { fd.Run(bgCtx); close(feedDone) }()
	go func() { sc.Run(bgCtx); close(snoozeDone) }()
	defer func() { stopBg(); <-feedDone; <-snoozeDone }()
	intake, sender, err := newReports(ctx, st, cfg.Config, log)
	if err != nil {
		return err
	}
	opts = append(opts, server.WithReports(intake, st, cfg.ReportsDir, log))
	if sender != nil {
		senderCtx, stopSender := context.WithCancel(ctx)
		senderDone := make(chan struct{})
		go func() { sender.Run(senderCtx); close(senderDone) }()
		defer func() { stopSender(); <-senderDone }()
	}
	ln, err := net.Listen("tcp", cfg.ListenAddr)
	if err != nil {
		return err
	}
	srv := &http.Server{
		Handler:           server.New(version, time.Now(), time.Now, opts...),
		ReadHeaderTimeout: 10 * time.Second,
		ErrorLog:          slog.NewLogLogger(log.Handler(), slog.LevelWarn),
	}

	served := make(chan error, 1)
	go func() { served <- srv.Serve(ln) }()
	log.Info("listening", "addr", ln.Addr().String(), "version", version)
	if ready != nil {
		ready(ln.Addr())
	}

	select {
	case err := <-served:
		return fmt.Errorf("server stopped: %w", err)
	case <-ctx.Done():
	}
	stop() // a second signal now kills the process at once

	log.Info("shutting down", "timeout", cfg.ShutdownTimeout.String())
	sctx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(sctx); err != nil {
		return fmt.Errorf("shutdown: %w", err)
	}
	if err := <-served; !errors.Is(err, http.ErrServerClosed) {
		return fmt.Errorf("server stopped: %w", err)
	}
	log.Info("stopped")
	return nil
}
