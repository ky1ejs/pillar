// Package snooze runs snoozes (FR-11 to FR-13): it stores each thread's
// return time, makes sure Gmail has the thread out of the inbox and labelled
// Snoozed, and at the return time puts it back in the inbox and alerts once.
//
// A return is two effects, Gmail's label change and then the alert, and the
// row records which is done (store.SnoozeSnoozed, SnoozeReturned, SnoozeDone):
//
//   - Gmail's change is repeatable, so it is retried until Gmail accepts it,
//     and only then does the row move on. A crash before that repeats it.
//   - The alert goes through notify's claims, at most once per device. A
//     crash after Gmail accepted the return and before the alert settles
//     retries the alert alone, without touching Gmail again; a crash while a
//     push is on the wire leaves it unconfirmed, and that return has no alert.
//
// Before returning a thread the scheduler marks its messages as handled by
// the change feed, so a message the feed has not reached yet, which is back
// in the inbox once the thread returns, alerts once through the return and
// not again through the feed and the rules.
//
// Logs carry thread and message ids only, never mail.
package snooze

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/store"
	"github.com/ky1ejs/pillar/service/internal/token"
)

// Label is the name of the Gmail label a snoozed thread carries (FR-11).
const Label = "Snoozed"

// Defaults for a Scheduler's zero fields.
const (
	DefaultMinBackoff = feed.DefaultMinBackoff
	DefaultMaxBackoff = feed.DefaultMaxBackoff
	// DefaultMaxWait is the longest the scheduler sleeps, so a clock that
	// jumps is noticed within it.
	DefaultMaxWait = time.Minute
	// rowMaxBackoff is the longest one snooze waits after Gmail refused it.
	rowMaxBackoff = time.Hour
	// doneRetention is how long a done snooze is kept, so a repeat of its
	// request is still one snooze.
	doneRetention = 7 * 24 * time.Hour
)

// Alerter sends a returning snooze's alert: notify.Notifier.
type Alerter interface {
	SnoozeAlert(ctx context.Context, messageID string, returnAt time.Time) error
}

// Scheduler runs snoozes. Gmail, Store and Log are required.
type Scheduler struct {
	Gmail *gmail.Client
	Store *store.Store
	// Alert sends each return's alert; nil sends none.
	Alert Alerter
	Log   *slog.Logger

	MinBackoff time.Duration // first wait after a passing failure
	MaxBackoff time.Duration // the longest wait after repeated ones
	MaxWait    time.Duration // the longest sleep; DefaultMaxWait if zero
	// WaitSignIn, if set (auth.Session's Wait), is how the scheduler waits
	// while signed out, as the change feed does.
	WaitSignIn func(context.Context) error

	now   func() time.Time
	after func(time.Duration) <-chan time.Time

	wakeOnce sync.Once
	wake     chan struct{}

	// Touched by Step alone.
	labelID string
	held    map[string]hold
}

// hold is one snooze waiting after Gmail refused it.
type hold struct {
	returnAt time.Time // the snooze it is for
	fails    int
	until    time.Time
}

func (s *Scheduler) defaults() {
	if s.MinBackoff <= 0 {
		s.MinBackoff = DefaultMinBackoff
	}
	if s.MaxBackoff < s.MinBackoff {
		s.MaxBackoff = max(DefaultMaxBackoff, s.MinBackoff)
	}
	if s.MaxWait <= 0 {
		s.MaxWait = DefaultMaxWait
	}
	if s.held == nil {
		s.held = map[string]hold{}
	}
}

func (s *Scheduler) clock() time.Time {
	if s.now != nil {
		return s.now()
	}
	return time.Now()
}

func (s *Scheduler) timer(d time.Duration) <-chan time.Time {
	if s.after != nil {
		return s.after(d)
	}
	return time.After(d)
}

func (s *Scheduler) wakeCh() chan struct{} {
	s.wakeOnce.Do(func() { s.wake = make(chan struct{}, 1) })
	return s.wake
}

// Wake makes a sleeping Run step at once.
func (s *Scheduler) Wake() {
	select {
	case s.wakeCh() <- struct{}{}:
	default:
	}
}

// Snooze stores a thread's snooze until at, to the second. A repeat of the
// same thread and time is one snooze; a new time replaces the old. A time in
// the past returns the thread at once.
func (s *Scheduler) Snooze(ctx context.Context, threadID string, at time.Time) error {
	changed, err := s.Store.PutSnooze(ctx, threadID, at, s.clock())
	if err != nil || !changed {
		return err
	}
	s.Log.Info("snooze stored", "thread_id", threadID, "return_at", at.UTC().Format(time.RFC3339))
	s.Wake()
	return nil
}

// Cancel removes a thread's snooze. Gmail is left as it is: the app puts the
// thread back in the inbox itself (FR-15).
func (s *Scheduler) Cancel(ctx context.Context, threadID string) error {
	return s.Store.CancelSnooze(ctx, threadID)
}

// List returns the snoozes still waiting to return, soonest first.
func (s *Scheduler) List(ctx context.Context) ([]store.Snooze, error) {
	all, err := s.Store.Snoozes(ctx)
	if err != nil {
		return nil, err
	}
	out := []store.Snooze{}
	for _, z := range all {
		if z.State == store.SnoozePending || z.State == store.SnoozeSnoozed {
			out = append(out, z)
		}
	}
	return out, nil
}

// Run steps until ctx ends: at once on start, so every overdue snooze returns
// (FR-13), then at each return time, after a Wake, or within MaxWait. It waits
// as the change feed does: while signed out until a sign-in or MaxWait; after
// a passing failure (a network error, a 401, 429 or 5xx from Gmail, a token
// endpoint outage, a store error, APNs busy or unreachable) MinBackoff,
// doubling up to MaxBackoff. A snooze that Gmail refused outright waits on its
// own (Step), so it neither blocks the others nor retries hot.
func (s *Scheduler) Run(ctx context.Context) {
	s.defaults()
	backoff := time.Duration(0)
	for {
		wait, err := s.Step(ctx)
		switch {
		case ctx.Err() != nil:
			return
		case err == nil:
			backoff = 0
		case errors.Is(err, token.ErrSignedOut):
			backoff, wait = 0, s.MaxWait
			s.Log.Debug("snooze scheduler waiting for sign-in")
			if s.WaitSignIn != nil {
				wctx, cancel := context.WithTimeout(ctx, wait)
				_ = s.WaitSignIn(wctx)
				cancel()
				continue
			}
		default:
			backoff = min(max(backoff*2, s.MinBackoff), s.MaxBackoff)
			wait = backoff
			s.Log.Warn("snooze step failed; backing off", "err", err, "retry_in", wait.String())
		}
		select {
		case <-s.timer(wait):
		case <-s.wakeCh():
		case <-ctx.Done():
			return
		}
	}
}

// Step does every snooze's work that is due and reports how long until the
// next is. A passing failure or a sign-out stops it and is returned. A snooze
// Gmail refused for another reason (a 4xx other than 404, which drops it) is
// kept and waits on its own, MinBackoff doubling up to an hour, logged at
// error each time: it is never dropped and never retried hot.
func (s *Scheduler) Step(ctx context.Context) (time.Duration, error) {
	s.defaults()
	now := s.clock()
	if err := s.Store.PruneSnoozes(ctx, now.Add(-doneRetention)); err != nil {
		return 0, err
	}
	rows, err := s.Store.Snoozes(ctx)
	if err != nil {
		return 0, err
	}
	wait := s.MaxWait
	live := map[string]bool{}
	for _, z := range rows {
		live[z.ThreadID] = true
		when := now
		if z.State == store.SnoozeSnoozed {
			when = z.ReturnAt
		}
		h, held := s.held[z.ThreadID]
		if held && !h.returnAt.Equal(z.ReturnAt) {
			delete(s.held, z.ThreadID)
			held = false
		}
		if held && h.until.After(when) {
			when = h.until
		}
		if when.After(now) {
			wait = min(wait, when.Sub(now))
			continue
		}
		err := s.work(ctx, z, now)
		var api *gmail.APIError
		if err != nil && (!errors.As(err, &api) || gmail.Retryable(err)) {
			return 0, err
		}
		if err == nil {
			delete(s.held, z.ThreadID)
			if z.State == store.SnoozePending && z.ReturnAt.After(now) {
				wait = min(wait, z.ReturnAt.Sub(now))
			}
			continue
		}
		h.returnAt = z.ReturnAt
		h.fails++
		d := min(s.MinBackoff<<min(h.fails-1, 20), rowMaxBackoff)
		h.until = now.Add(d)
		s.held[z.ThreadID] = h
		wait = min(wait, d)
		s.Log.Error("Gmail refused a snooze's change; keeping it and trying again", "thread_id", z.ThreadID,
			"state", z.State, "err", err, "attempts", h.fails, "retry_in", d.String())
	}
	for id := range s.held {
		if !live[id] {
			delete(s.held, id)
		}
	}
	return wait, nil
}

// work does the one thing a due snooze needs next.
func (s *Scheduler) work(ctx context.Context, z store.Snooze, now time.Time) error {
	switch {
	case z.State == store.SnoozeReturned:
		return s.alert(ctx, z)
	case !z.ReturnAt.After(now):
		return s.returnThread(ctx, z)
	case z.State == store.SnoozePending:
		return s.apply(ctx, z)
	}
	return nil
}

// apply makes sure Gmail has the thread labelled Snoozed and out of the inbox
// (FR-11). The app normally did this already; repeating it is harmless.
func (s *Scheduler) apply(ctx context.Context, z store.Snooze) error {
	label, err := s.label(ctx)
	if err != nil {
		return err
	}
	if gone, err := s.modify(ctx, z, []string{label}, []string{"INBOX"}); gone || err != nil {
		return err
	}
	moved, err := s.Store.AdvanceSnooze(ctx, z, store.SnoozeSnoozed, "", s.clock())
	if err != nil || moved {
		return err
	}
	// The snooze changed while Gmail was asked. A new time is applied on the
	// next step; a cancel wants the thread in the inbox, so undo.
	if _, ok, err := s.Store.GetSnooze(ctx, z.ThreadID); err != nil || ok {
		return err
	}
	if err := s.Gmail.ModifyThread(ctx, z.ThreadID, []string{"INBOX"}, []string{label}); err != nil && !gmail.IsNotFound(err) {
		s.Log.Error("snooze cancelled while it was applied, and the thread could not be put back in the inbox",
			"thread_id", z.ThreadID, "err", err)
	}
	return nil
}

// returnThread puts the thread back in the inbox and takes Snoozed off
// (FR-12), then sends the alert. The row moves on only once Gmail accepts.
func (s *Scheduler) returnThread(ctx context.Context, z store.Snooze) error {
	msgs, err := s.Gmail.Thread(ctx, z.ThreadID)
	if gmail.IsNotFound(err) {
		return s.drop(ctx, z)
	}
	if err != nil {
		return err
	}
	newest := ""
	for _, m := range msgs {
		// Back in the inbox, a message the feed has not reached would
		// alert again through it.
		if err := s.Store.MarkEmitted(ctx, m.ID, s.clock()); err != nil {
			return err
		}
		if !slices.Contains(m.LabelIDs, "DRAFT") {
			newest = m.ID // Gmail lists a thread's messages oldest first
		}
	}
	label, err := s.label(ctx)
	if err != nil {
		return err
	}
	if gone, err := s.modify(ctx, z, []string{"INBOX"}, []string{label}); gone || err != nil {
		return err
	}
	moved, err := s.Store.AdvanceSnooze(ctx, z, store.SnoozeReturned, newest, s.clock())
	if err != nil || !moved {
		// Cancelled meanwhile: the thread is in the inbox, as a cancel
		// wants, with no alert. A new time snoozes it again on the next step.
		return err
	}
	s.Log.Info("snooze returned", "thread_id", z.ThreadID, "message_id", newest)
	z.State, z.MessageID = store.SnoozeReturned, newest
	return s.alert(ctx, z)
}

// alert sends a returned snooze's alert and marks it done. A passing failure
// keeps it returned, to try the alert again; a refusal gives the alert up.
func (s *Scheduler) alert(ctx context.Context, z store.Snooze) error {
	if z.MessageID != "" && s.Alert != nil {
		err := s.Alert.SnoozeAlert(ctx, z.MessageID, z.ReturnAt)
		if err != nil && (feed.IsTransient(err) || ctx.Err() != nil) {
			return err
		}
		if err != nil {
			s.Log.Error("snooze returned without an alert: APNs refused it", "thread_id", z.ThreadID,
				"message_id", z.MessageID, "err", err)
		}
	}
	_, err := s.Store.AdvanceSnooze(ctx, z, store.SnoozeDone, z.MessageID, s.clock())
	return err
}

// modify changes the thread's labels. A 404 drops the snooze and reports
// gone.
func (s *Scheduler) modify(ctx context.Context, z store.Snooze, add, remove []string) (gone bool, err error) {
	err = s.Gmail.ModifyThread(ctx, z.ThreadID, add, remove)
	if gmail.IsNotFound(err) {
		return true, s.drop(ctx, z)
	}
	var api *gmail.APIError
	if errors.As(err, &api) && api.Status == http.StatusBadRequest {
		s.labelID = "" // the label may have been deleted: look it up again
	}
	return false, err
}

// drop forgets a snooze whose thread Gmail no longer has.
func (s *Scheduler) drop(ctx context.Context, z store.Snooze) error {
	s.Log.Warn("snoozed thread is gone from Gmail; dropping its snooze", "thread_id", z.ThreadID)
	return s.Store.DropSnooze(ctx, z)
}

// label returns the Snoozed label's id, making the label if Gmail lacks it.
func (s *Scheduler) label(ctx context.Context) (string, error) {
	if s.labelID != "" {
		return s.labelID, nil
	}
	for try := 0; ; try++ {
		labels, err := s.Gmail.Labels(ctx)
		if err != nil {
			return "", err
		}
		for _, l := range labels {
			if l.Type == "user" && strings.EqualFold(l.Name, Label) {
				s.labelID = l.ID
				return l.ID, nil
			}
		}
		l, err := s.Gmail.CreateLabel(ctx, Label)
		var api *gmail.APIError
		if errors.As(err, &api) && api.Status == http.StatusConflict && try == 0 {
			continue // made meanwhile: list again
		}
		if err != nil {
			return "", err
		}
		s.Log.Info("created the Snoozed label")
		s.labelID = l.ID
		return l.ID, nil
	}
}
