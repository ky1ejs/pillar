package reports

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/ky1ejs/pillar/service/internal/orca"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Sender timing.
const (
	// firstRetry is the wait after a report's first failed try. It doubles
	// with each further try, up to maxRetry.
	firstRetry = 5 * time.Second
	maxRetry   = time.Hour
	// MaxAge is how long a report is tried for, from its first try that Orca
	// may have recorded: only such a try uses its Idempotency-Key. It is well inside the 30 days Orca keeps
	// a key, so every retry of a request Orca did take finds the task it
	// made rather than making another. A report never tried never expires.
	MaxAge = 7 * 24 * time.Hour
	// idle is the longest the sender sleeps with nothing due, in case a wake
	// was missed.
	idle = 10 * time.Minute
)

// SenderStore is what the sender needs from store.Store.
type SenderStore interface {
	DueReports(ctx context.Context, t time.Time) ([]store.Report, error)
	NextReportAt(ctx context.Context) (time.Time, bool, error)
	StartReportAttempt(ctx context.Context, number int64, t time.Time) (int, error)
	ClearFirstTry(ctx context.Context, number int64) error
	SettleReport(ctx context.Context, number int64, state, orcaTask string, next time.Time) error
}

// Creator creates an Orca task: orca.Client.
type Creator interface {
	CreateTask(ctx context.Context, idempotencyKey string, task []byte) (orca.Task, error)
}

// Sender sends each stored report to Orca as one task.
//
// Each report is sent under one Idempotency-Key, built from its number and
// Bugger id, and with the body fixed when it arrived. So a retry after a
// timeout, a 5xx or a restart, when Orca may have made the task already, gets
// that task back (200) instead of a second one. The sender counts each try
// in the store before the request. A report still unsent MaxAge after its
// first try that Orca may have recorded is given up on, so no retry outlives
// Orca's memory of its key.
type Sender struct {
	Store SenderStore
	Orca  Creator
	Log   *slog.Logger
	Now   func() time.Time

	wake chan struct{}
	// pausedUntil holds every report back after a failure about Orca as a
	// whole (no answer, the key, the address, a rate limit), so a down or
	// rate-limiting Orca isn't asked once per waiting report. outages counts
	// such failures in a row, for the pause's length.
	pausedUntil time.Time
	outages     int
	// own counts each report's own 408, 409 and 5xx tries in a row, for its
	// own wait. Tries that paused every report don't count. It is kept in
	// memory, so a restart starts every report's count afresh.
	own map[int64]int
}

// NewSender returns a sender. Run it, and call Wake when a report arrives.
func NewSender(st SenderStore, c Creator, log *slog.Logger, now func() time.Time) *Sender {
	return &Sender{Store: st, Orca: c, Log: log, Now: now, wake: make(chan struct{}, 1), own: map[int64]int{}}
}

// Wake makes Run look for due reports now. It never blocks.
func (s *Sender) Wake() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

// Run sends due reports until ctx ends. Reports stored while Orca intake was
// off, or before a restart, are due at once.
func (s *Sender) Run(ctx context.Context) {
	for {
		wait := s.sendDue(ctx)
		if ctx.Err() != nil {
			return
		}
		t := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			t.Stop()
			return
		case <-s.wake:
			t.Stop()
		case <-t.C:
		}
	}
}

// sendDue tries every due report once, oldest first, stopping only at a
// failure about Orca as a whole, and returns how long to wait before looking
// again. A failure about one report backs off that report alone.
func (s *Sender) sendDue(ctx context.Context) time.Duration {
	if wait := s.pausedUntil.Sub(s.Now()); wait > 0 {
		return min(wait, idle)
	}
	due, err := s.Store.DueReports(ctx, s.Now())
	if err != nil {
		s.Log.Warn("reading due reports failed", "error", err)
		return firstRetry
	}
	for _, r := range due {
		if !s.send(ctx, r) {
			break
		}
	}
	next, ok, err := s.Store.NextReportAt(ctx)
	if err != nil {
		s.Log.Warn("reading due reports failed", "error", err)
		return firstRetry
	}
	if !ok {
		return idle
	}
	return min(max(next.Sub(s.Now()), s.pausedUntil.Sub(s.Now()), 0), idle)
}

// send tries one report and settles it. It returns false after a failure
// about Orca as a whole, which pauses every report.
func (s *Sender) send(ctx context.Context, r store.Report) bool {
	now := s.Now()
	if !r.FirstTried.IsZero() && now.Sub(r.FirstTried) > MaxAge {
		delete(s.own, r.Number)
		s.settle(ctx, r.Number, store.ReportExpired, "", now)
		s.Log.Error("report not sent to Orca in time; given up", "report", r.Number, "attempts", r.Attempts)
		return true
	}
	attempt, err := s.Store.StartReportAttempt(ctx, r.Number, now)
	if err != nil {
		s.Log.Warn("recording a report attempt failed", "report", r.Number, "error", err)
		return false
	}
	task, err := s.Orca.CreateTask(ctx, IdempotencyKey(r.Number, r.BuggerID), r.Task)
	if ctx.Err() != nil {
		return false // shutting down; the next start tries again with the same key
	}
	var se *orca.StatusError
	if err == nil || (errors.As(err, &se) && !se.Retryable()) {
		delete(s.own, r.Number) // settled for good
	}
	switch {
	case err == nil:
		s.outages = 0
		s.settle(ctx, r.Number, store.ReportSent, task.DisplayID, now)
		s.Log.Info("report sent to Orca", "report", r.Number, "task", task.DisplayID, "attempts", attempt)
		return true
	case errors.As(err, &se) && !se.Retryable():
		s.outages = 0
		s.settle(ctx, r.Number, store.ReportFailed, "", now)
		s.Log.Error("Orca refused a report; not retried", "report", r.Number, "status", se.Status, "code", se.Code)
		return true
	case errors.As(err, &se) && !se.Global():
		// A 408, 409 or 5xx for this request: this report waits alone, so
		// one Orca can't store never holds back the others.
		s.outages = 0
		s.own[r.Number]++
		wait := backoff(s.own[r.Number])
		s.settle(ctx, r.Number, store.ReportPending, "", s.Now().Add(wait))
		s.Log.Warn("Orca failed a report; will retry it", "report", r.Number, "attempts", attempt,
			"retry_in", wait.String(), "status", se.Status, "code", se.Code)
		return true
	}
	s.outages++
	wait := backoff(s.outages)
	if se != nil {
		wait = max(wait, se.RetryAfter)
		// A 401, 403, 404 or 429 never used the key. If this try started
		// the report's 7 days, it didn't: a report tried only under a wrong
		// key still goes once the key is right, however long that takes.
		if r.FirstTried.IsZero() {
			if err := s.Store.ClearFirstTry(ctx, r.Number); err != nil {
				s.Log.Warn("recording a report's state failed", "report", r.Number, "error", err)
			}
		}
	}
	s.pausedUntil = s.Now().Add(wait)
	s.settle(ctx, r.Number, store.ReportPending, "", s.pausedUntil)
	s.Log.Warn("Orca is unreachable or refusing the service; all reports wait", "report", r.Number,
		"attempts", attempt, "retry_in", wait.String(), "error", err)
	return false
}

// backoff is the wait after the nth failure in a row: firstRetry, doubling
// to at most maxRetry.
func backoff(n int) time.Duration {
	return min(firstRetry<<min(max(n-1, 0), 20), maxRetry)
}

func (s *Sender) settle(ctx context.Context, n int64, state, task string, next time.Time) {
	if err := s.Store.SettleReport(ctx, n, state, task, next); err != nil {
		s.Log.Warn("recording a report's state failed", "report", n, "error", err)
	}
}
