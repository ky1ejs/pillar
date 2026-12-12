// Command pillar-service is Pillar's mail service: it decides notifications
// and pushes them, and runs snooze (FOUNDING.md). It reads its config,
// logs structured lines, serves its endpoints and shuts down cleanly on
// SIGTERM.
//
// Logs never carry mail content: no sender, subject, body or address. Log ids
// and counts only.
package main

import (
	"context"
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
	if err := run(context.Background(), os.Getenv, os.Stdout, nil); err != nil {
		fmt.Fprintln(os.Stderr, "pillar-service:", err)
		os.Exit(1)
	}
}

// run serves until ctx ends or the process gets SIGTERM or SIGINT, then
// lets in-flight requests finish. ready, if not nil, is called with the
// listening address once the server accepts connections.
func run(ctx context.Context, getenv func(string) string, logOut io.Writer, ready func(net.Addr)) error {
	ctx, stop := signal.NotifyContext(ctx, syscall.SIGTERM, os.Interrupt)
	defer stop()

	cfg, err := config.Load(getenv)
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
	pusher, err := newPusher(cfg.APNs, cfg.APNsTopic, log)
	if err != nil {
		return err
	}
	// The change feed. While signed out it gets token.ErrSignedOut and waits
	// out each interval. Each new message goes to the notification rules,
	// then to APNs.
	gm := gmail.New(egress.NewClient(), gmail.BaseURL, tokens)
	fd, rl, nt := newPipeline(gm, st, pusher, tokens, cfg, log)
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
	intake, sender, err := newReports(ctx, st, cfg, log)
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
