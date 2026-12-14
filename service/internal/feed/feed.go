// Package feed is the change feed: it polls Gmail's history.list from the
// stored history id and hands each message newly added to INBOX to a handler,
// once.
//
// Ordering is what keeps it to once:
//   - the history id is stored only after every event of a poll is handled,
//     so a crash or a failed handler means the next poll sees them again;
//   - each handled message is recorded in the store, so that next poll skips
//     the ones already handled, even after a restart;
//   - with the history id, the poll's start is stored (store.BeginFeedPass,
//     store.FinishFeedPass): the feed never offers a message that arrived
//     before it again, so only then may that message's push claims age out.
//
// Logs carry message ids, history ids and counts only, never a header value.
package feed

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/store"
	"github.com/ky1ejs/pillar/service/internal/token"
)

// Defaults for a Feed's zero fields.
const (
	DefaultInterval   = 30 * time.Second
	DefaultMinBackoff = 5 * time.Second
	DefaultMaxBackoff = 5 * time.Minute
	// DefaultMaxAttempts is how many non-retryable failures one message gets
	// before the feed skips it.
	DefaultMaxAttempts = 5
	// How long a handled message id is kept. Far longer than one poll
	// interval, so a retried poll always finds it.
	emittedRetention = 7 * 24 * time.Hour
)

// Headers are the headers each event carries: exactly those the notification
// rules read, and no more (rules' TestFeedHeadersAreTheOnesTheRulesRead).
var Headers = []string{"From", "Subject", "List-Id", "List-Unsubscribe", "Precedence", "Auto-Submitted"}

// Handler takes one new inbox message. An error stops the poll, and the
// message is offered again on the next one. An error counts toward
// MaxAttempts unless it is retryable, a sign-out, or marked with Transient.
type Handler func(context.Context, gmail.Message) error

// Transient marks a handler error as a passing failure of something the
// handler depends on (its store, a lookup unrelated to this message), not of
// the message: it never counts toward MaxAttempts. errors.Is and errors.As
// still see the error it wraps. Transient(nil) is nil.
func Transient(err error) error {
	if err == nil {
		return nil
	}
	return &transientError{err: err}
}

// Backoff is Transient for a passing failure worth waiting out, such as a
// push service that is unreachable or answers 429 or 5xx: it never counts
// toward MaxAttempts, and Run waits as it does after a retryable Gmail error,
// MinBackoff doubling up to MaxBackoff, rather than the interval.
// Backoff(nil) is nil.
func Backoff(err error) error {
	if err == nil {
		return nil
	}
	return &transientError{err: err, backoff: true}
}

type transientError struct {
	err     error
	backoff bool
}

func (e *transientError) Error() string { return e.err.Error() }
func (e *transientError) Unwrap() error { return e.err }

// IsTransient reports whether err, or an error it wraps, was marked with
// Transient.
func IsTransient(err error) bool {
	var t *transientError
	return errors.As(err, &t)
}

func isBackoff(err error) bool {
	var t *transientError
	return errors.As(err, &t) && t.backoff
}

// Feed polls Gmail. Gmail, Store, Handle and Log are required.
type Feed struct {
	Gmail  *gmail.Client
	Store  *store.Store
	Handle Handler
	Log    *slog.Logger

	Interval   time.Duration // between polls; DefaultInterval if zero
	MinBackoff time.Duration // first wait after a retryable error
	MaxBackoff time.Duration // the longest wait after repeated errors
	// MaxAttempts is how many non-retryable failures (a handler error, or a
	// messages.get error that is neither 404 nor retryable) one message gets
	// before the feed records it as skipped and moves on; DefaultMaxAttempts
	// if zero. Retryable errors never count.
	MaxAttempts int

	// WaitSignIn, if set (auth.Session's Wait), is how the feed waits while
	// signed out: it polls as soon as a sign-in stores a token, or at the
	// next Interval, whichever is first.
	WaitSignIn func(context.Context) error

	now   func() time.Time
	sleep func(context.Context, time.Duration) error
}

func (f *Feed) defaults() {
	if f.Interval <= 0 {
		f.Interval = DefaultInterval
	}
	if f.MinBackoff <= 0 {
		f.MinBackoff = DefaultMinBackoff
	}
	if f.MaxBackoff < f.MinBackoff {
		f.MaxBackoff = max(DefaultMaxBackoff, f.MinBackoff)
	}
	if f.MaxAttempts <= 0 {
		f.MaxAttempts = DefaultMaxAttempts
	}
	if f.now == nil {
		f.now = time.Now
	}
	if f.sleep == nil {
		f.sleep = sleep
	}
}

func sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Run polls until ctx ends. After a network error, a 429 or a 5xx, or a
// handler error marked with Backoff, it waits MinBackoff, doubling on each further failure up to MaxBackoff, instead of
// the interval.
func (f *Feed) Run(ctx context.Context) {
	f.defaults()
	backoff := time.Duration(0)
	for {
		err := f.Poll(ctx)
		wait := f.Interval
		switch {
		case ctx.Err() != nil:
			return
		case err == nil:
			backoff = 0
		case errors.Is(err, token.ErrSignedOut):
			backoff = 0
			f.Log.Debug("feed waiting for sign-in")
			if f.WaitSignIn != nil {
				wctx, cancel := context.WithTimeout(ctx, wait)
				_ = f.WaitSignIn(wctx)
				cancel()
				continue
			}
		case gmail.Retryable(err), isBackoff(err):
			backoff = min(max(backoff*2, f.MinBackoff), f.MaxBackoff)
			wait = backoff
			f.Log.Warn("feed poll failed; backing off", "err", err, "retry_in", wait.String())
		default:
			backoff = 0
			f.Log.Error("feed poll failed", "err", err)
		}
		if f.sleep(ctx, wait) != nil {
			return
		}
	}
}

// Poll runs one poll. With no stored history id it stores the mailbox's
// current one and emits nothing, so a first start never replays old mail.
func (f *Feed) Poll(ctx context.Context) error {
	f.defaults()
	start, ok, err := f.Store.HistoryID(ctx)
	if err != nil {
		return err
	}
	if !ok {
		return f.restart(ctx, slog.LevelInfo, "feed starting at the current history id", "")
	}

	// Every message that arrived before this poll began is in its history,
	// so once the poll finishes the feed has passed them all.
	pass, err := f.Store.BeginFeedPass(ctx, f.now())
	if err != nil {
		return err
	}
	var added []string
	seen := map[string]bool{}
	latest, page := start, ""
	for {
		p, err := f.Gmail.History(ctx, start, page, "messageAdded")
		if gmail.IsNotFound(err) {
			return f.restart(ctx, slog.LevelWarn, "stored history id expired; resuming from the current one", start)
		}
		if err != nil {
			return err
		}
		for _, h := range p.History {
			for _, a := range h.MessagesAdded {
				m := gmail.Message{ID: a.Message.ID, LabelIDs: a.Message.LabelIDs}
				if m.HasLabel("INBOX") && !seen[m.ID] {
					seen[m.ID] = true
					added = append(added, m.ID)
				}
			}
		}
		if p.HistoryID != "" {
			latest = p.HistoryID
		}
		if p.NextPageToken == "" {
			break
		}
		page = p.NextPageToken
	}

	emitted := 0
	for _, id := range added {
		ok, err := f.emit(ctx, id)
		if err != nil {
			return err
		}
		if ok {
			emitted++
		}
	}
	if latest != start {
		if err := f.Store.SetHistoryID(ctx, latest); err != nil {
			return err
		}
	}
	if err := f.Store.FinishFeedPass(ctx, pass); err != nil {
		return err
	}
	if err := f.Store.PruneEmitted(ctx, f.now().Add(-emittedRetention)); err != nil {
		return err
	}
	if err := f.Store.PruneFailures(ctx, f.now().Add(-emittedRetention)); err != nil {
		return err
	}
	if emitted > 0 {
		f.Log.Info("feed poll", "emitted", emitted, "history_id", latest)
	}
	return nil
}

// emit hands one message to the handler unless it was handled before or has
// left the inbox since it arrived. It reports whether it emitted.
func (f *Feed) emit(ctx context.Context, id string) (bool, error) {
	done, err := f.Store.Emitted(ctx, id)
	if err != nil || done {
		return false, err
	}
	if _, skipped, err := f.Store.Skipped(ctx, id); err != nil || skipped {
		return false, err
	}
	m, err := f.Gmail.Metadata(ctx, id, Headers...)
	if gmail.IsNotFound(err) {
		f.Log.Debug("new message gone before it was read", "message_id", id)
		return false, nil
	}
	if err != nil {
		return false, f.failed(ctx, id, "metadata_error", err)
	}
	if !m.HasLabel("INBOX") {
		return false, nil
	}
	if err := f.Handle(ctx, m); err != nil {
		return false, f.failed(ctx, id, "handler_error", fmt.Errorf("handling message %s: %w", id, err))
	}
	if err := f.Store.MarkEmitted(ctx, id, f.now()); err != nil {
		return false, err
	}
	f.Log.Debug("new inbox message", "message_id", id, "thread_id", m.ThreadID)
	return true, nil
}

// failed deals with a message that failed with err. Only an error that is
// known to be about the message counts one attempt: a handler error not
// marked with Transient, or an
// HTTP answer from Gmail that is a 4xx other than 404 and is not Retryable.
// Anything else says nothing about the message and is returned as it is: a
// retryable error, a sign-out, a cancelled context (checked on ctx itself too,
// since a handler may not wrap context.Canceled), and any error that is not
// an answer from Gmail, such as a response body cut off mid-read or a token
// error. At MaxAttempts the message is recorded as skipped and nil is returned,
// so the poll goes on. The log line carries ids and the reason code only,
// never err, which could quote the message.
func (f *Feed) failed(ctx context.Context, id, reason string, err error) error {
	if ctx.Err() != nil || gmail.Retryable(err) || errors.Is(err, token.ErrSignedOut) || errors.Is(err, context.Canceled) || IsTransient(err) {
		return err
	}
	if reason == "metadata_error" {
		var api *gmail.APIError
		if !errors.As(err, &api) || api.Status < 400 || api.Status >= 500 || api.Status == http.StatusNotFound {
			return err
		}
	}
	n, serr := f.Store.RecordFailure(ctx, id, f.now())
	if serr != nil {
		return serr
	}
	if n < f.MaxAttempts {
		return err
	}
	if serr := f.Store.Skip(ctx, id, reason, f.now()); serr != nil {
		return serr
	}
	f.Log.Error("feed skipped a message that kept failing", "message_id", id, "reason", reason, "attempts", n)
	return nil
}

// restart stores the mailbox's current history id without emitting anything.
// Every message that arrived before it, handled or not, is passed for good.
func (f *Feed) restart(ctx context.Context, level slog.Level, msg, old string) error {
	pass, err := f.Store.BeginFeedPass(ctx, f.now())
	if err != nil {
		return err
	}
	id, err := f.Gmail.Profile(ctx)
	if err != nil {
		return err
	}
	if err := f.Store.SetHistoryID(ctx, id); err != nil {
		return err
	}
	if err := f.Store.FinishFeedPass(ctx, pass); err != nil {
		return err
	}
	f.Log.Log(ctx, level, msg, "old_history_id", old, "history_id", id)
	return nil
}
