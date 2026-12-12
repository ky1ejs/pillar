package main

import (
	"context"
	"log/slog"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/config"
	"github.com/ky1ejs/pillar/service/internal/egress"
	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/notify"
	"github.com/ky1ejs/pillar/service/internal/orca"
	"github.com/ky1ejs/pillar/service/internal/reports"
	"github.com/ky1ejs/pillar/service/internal/rules"
	"github.com/ky1ejs/pillar/service/internal/snooze"
	"github.com/ky1ejs/pillar/service/internal/store"
	"github.com/ky1ejs/pillar/service/internal/token"
)

// newPusher builds the APNs client from its settings, through the egress
// client like every outbound call. With no key configured it logs once that
// pushes are off and returns nil, so the notifier drops every push. A key
// that won't load stops the service.
func newPusher(a *config.APNs, topic string, log *slog.Logger) (notify.Sender, error) {
	if a == nil {
		log.Warn("pushes are off: PILLAR_APNS_KEY_FILE, PILLAR_APNS_KEY_ID and PILLAR_APNS_TEAM_ID are unset; decisions are logged and nothing is sent")
		return nil, nil
	}
	key, err := apns.LoadKey(a.KeyFile)
	if err != nil {
		return nil, err
	}
	return apns.New(egress.NewClient(), apns.NewSigner(key, a.KeyID, a.TeamID), topic), nil
}

// newPipeline wires the change feed to the notification rules and the rules
// to APNs: feed, then rules, then the notifier's pushes. pusher nil means
// pushes are off. It returns the feed, to run, the rules, whose MuteSender
// the mute endpoint calls, and the notifier, to Recover before the feed runs.
func newPipeline(gm *gmail.Client, st *store.Store, pusher notify.Sender, tokens token.Source, cfg config.Config, log *slog.Logger) (*feed.Feed, *rules.Rules, *notify.Notifier) {
	rl := &rules.Rules{Gmail: gm, Store: st, VIP: rules.NewVIPList(cfg.VIPFile, log), Log: log, DigestLabel: cfg.DigestLabel}
	nt := &notify.Notifier{Rules: rl, Store: st, APNs: pusher, Log: log, MaxUnknownFailures: cfg.APNsMaxUnknownFailures}
	fd := &feed.Feed{
		Gmail:       gm,
		Store:       st,
		Handle:      nt.Handle,
		Log:         log,
		Interval:    cfg.PollInterval,
		MaxAttempts: cfg.FeedMaxAttempts,
	}
	if w, ok := tokens.(interface{ Wait(context.Context) error }); ok {
		fd.WaitSignIn = w.Wait
	}
	return fd, rl, nt
}

// newScheduler builds the snooze scheduler, whose returns alert through the
// notifier. Like the feed, it waits on the session while signed out.
func newScheduler(gm *gmail.Client, st *store.Store, nt *notify.Notifier, tokens token.Source, log *slog.Logger) *snooze.Scheduler {
	sc := &snooze.Scheduler{Gmail: gm, Store: st, Alert: nt, Log: log}
	if w, ok := tokens.(interface{ Wait(context.Context) error }); ok {
		sc.WaitSignIn = w.Wait
	}
	return sc
}

// newReports wires Bugger report intake (FOUNDING.md, follow-up C): the
// intake stores each report, and the sender, when an Orca API key is set,
// sends it to Orca with its screenshots through the egress client, then
// deletes them. Its egress client may take as long as the largest upload
// needs; each request gets a deadline scaled to its body. With no key it logs once that
// Orca intake is off and returns a nil sender; the reports stay stored, and a
// later start with a key sends them.
func newReports(ctx context.Context, st *store.Store, cfg config.Config, log *slog.Logger) (*reports.Intake, *reports.Sender, error) {
	in := &reports.Intake{Dir: cfg.ReportsDir, Store: st, Log: log, Now: time.Now}
	if err := in.Clean(ctx); err != nil {
		return nil, nil, err
	}
	if cfg.OrcaAPIKey == "" {
		log.Warn("Orca intake is off: PILLAR_ORCA_API_KEY is unset; Bugger reports are stored and sent once a key is set")
		return in, nil, nil
	}
	sender := reports.NewSender(st, orca.New(egress.NewClientTimeout(orca.UploadDeadline(orca.MaxBody)), orca.BaseURL, string(cfg.OrcaAPIKey)), in, log, time.Now)
	in.Wake = sender.Wake
	return in, sender, nil
}
