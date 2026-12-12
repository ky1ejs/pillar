// Command pillar-service is Pillar's mail service: it will decide
// notifications and run snooze (FOUNDING.md). This is its skeleton: config,
// structured logs, a health endpoint and a clean shutdown on SIGTERM.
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
	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/rules"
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
	// The change feed. While signed out it gets token.ErrSignedOut and waits
	// out each interval. Each new message goes to the notification rules,
	// which log their decision; nothing is pushed yet.
	gm := gmail.New(egress.NewClient(), gmail.BaseURL, tokens)
	rl := &rules.Rules{Gmail: gm, Store: st, VIP: rules.NewVIPList(cfg.VIPFile, log), Log: log, DigestLabel: cfg.DigestLabel}
	fd := &feed.Feed{
		Gmail:       gm,
		Store:       st,
		Handle:      rl.Handle,
		Log:         log,
		Interval:    cfg.PollInterval,
		MaxAttempts: cfg.FeedMaxAttempts,
	}
	if w, ok := tokens.(interface{ Wait(context.Context) error }); ok {
		fd.WaitSignIn = w.Wait
	}
	feedCtx, stopFeed := context.WithCancel(ctx)
	feedDone := make(chan struct{})
	go func() { fd.Run(feedCtx); close(feedDone) }()
	defer func() { stopFeed(); <-feedDone }()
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
