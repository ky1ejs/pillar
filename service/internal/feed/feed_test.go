package feed

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/store"
)

type harness struct {
	t      *testing.T
	gmail  *gmailtest.Server
	dbPath string
	store  *store.Store
	logs   *bytes.Buffer
	mu     sync.Mutex
	events []gmail.Message
	fail   string // the handler refuses this message id
}

func newHarness(t *testing.T) *harness {
	h := &harness{t: t, gmail: gmailtest.New(t), dbPath: filepath.Join(t.TempDir(), "pillar.db"), logs: &bytes.Buffer{}}
	h.reopen()
	return h
}

// reopen closes the store and opens it again, as a restart does.
func (h *harness) reopen() {
	if h.store != nil {
		h.store.Close()
	}
	s, err := store.Open(context.Background(), h.dbPath)
	if err != nil {
		h.t.Fatal(err)
	}
	h.store = s
	h.t.Cleanup(func() { s.Close() })
}

// feed returns a new Feed over the harness, as a fresh process would build.
func (h *harness) feed() *Feed {
	return &Feed{
		Gmail: h.gmail.GmailClient(),
		Store: h.store,
		Log:   slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
		Handle: func(_ context.Context, m gmail.Message) error {
			h.mu.Lock()
			defer h.mu.Unlock()
			if m.ID == h.fail {
				return errors.New("handler refused")
			}
			h.events = append(h.events, m)
			return nil
		},
	}
}

func (h *harness) poll() {
	h.t.Helper()
	if err := h.feed().Poll(context.Background()); err != nil {
		h.t.Fatalf("poll: %v", err)
	}
}

func (h *harness) emitted() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	var ids []string
	for _, e := range h.events {
		ids = append(ids, e.ID)
	}
	return ids
}

func (h *harness) storedHistoryID() string {
	id, _, err := h.store.HistoryID(context.Background())
	if err != nil {
		h.t.Fatal(err)
	}
	return id
}

func msg(id string, labels ...string) gmailtest.Message {
	return gmailtest.Message{
		ID: id, LabelIDs: labels,
		Headers: []gmail.Header{
			{Name: "From", Value: "Grace Sender <grace.sender@example.com>"},
			{Name: "Subject", Value: "Quarterly plum harvest"},
			{Name: "List-Id", Value: "<orchard.example.com>"},
			// Headers the rules don't read, which the feed must not ask for.
			{Name: "To", Value: "me@example.com"},
			{Name: "Date", Value: "Tue, 1 Dec 2026 09:00:00 +0000"},
		},
		Snippet: "The plums are ready to pick",
		Body:    "The plums are ready to pick this weekend.",
	}
}

func TestFirstPollStartsFromNowAndEmitsNothing(t *testing.T) {
	h := newHarness(t)
	h.gmail.Deliver(msg("old1", "INBOX"))
	h.poll()
	if got := h.emitted(); got != nil {
		t.Errorf("first poll emitted %v", got)
	}
	if got := h.storedHistoryID(); got != h.gmail.HistoryID() {
		t.Errorf("stored history id = %q, want the profile's %q", got, h.gmail.HistoryID())
	}
}

func TestNewInboxMessageYieldsExactlyOneEvent(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("m1", "INBOX", "UNREAD"))
	h.poll()
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"m1"}) {
		t.Fatalf("emitted %v, want [m1]", got)
	}
	e := h.events[0]
	if e.Header("From") != "Grace Sender <grace.sender@example.com>" || e.Header("List-Id") == "" || !e.HasLabel("UNREAD") {
		t.Errorf("event = %+v, want its headers and labels", e)
	}
	if e.Header("To") != "" || e.Header("Date") != "" {
		t.Errorf("event = %+v, holds a header the rules don't read", e)
	}
	if got := h.storedHistoryID(); got != h.gmail.HistoryID() {
		t.Errorf("stored history id = %q, want %q", got, h.gmail.HistoryID())
	}
	// The metadata read asks for exactly Headers.
	for _, c := range h.gmail.Calls() {
		if !strings.HasSuffix(c.Path, "/messages/m1") {
			continue
		}
		q, err := url.ParseQuery(c.Query)
		if err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(q["metadataHeaders"], Headers) || q.Get("format") != "metadata" {
			t.Errorf("metadata read asked %v, want format=metadata and metadataHeaders %v", q, Headers)
		}
	}
}

func TestMessageAddedWithoutInboxYieldsNone(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("sent1", "SENT"))
	h.gmail.Deliver(msg("filed1", "Label_9"))
	// Arrived in the inbox, then archived before the poll read it.
	h.gmail.Deliver(msg("archived1", "INBOX"))
	if err := h.gmail.GmailClient().ModifyMessage(context.Background(), "archived1", nil, []string{"INBOX"}); err != nil {
		t.Fatal(err)
	}
	h.poll()
	if got := h.emitted(); got != nil {
		t.Errorf("emitted %v, want none", got)
	}
}

func TestManyPagesAndDuplicatesInOnePoll(t *testing.T) {
	h := newHarness(t)
	h.gmail.PageSize = 2
	h.poll()
	for _, id := range []string{"p1", "p2", "p3", "p4", "p5"} {
		h.gmail.Deliver(msg(id, "INBOX"))
	}
	h.gmail.Deliver(msg("p2", "INBOX")) // the same id in two records
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"p1", "p2", "p3", "p4", "p5"}) {
		t.Errorf("emitted %v", got)
	}
}

func TestRestartBetweenPollsEmitsNothingTwice(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("r1", "INBOX"))
	h.poll()

	h.reopen()
	h.gmail.Deliver(msg("r2", "INBOX"))
	h.poll()
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"r1", "r2"}) {
		t.Errorf("emitted %v, want [r1 r2]", got)
	}
}

func TestFailedHandlerRetriesOnlyWhatIsLeft(t *testing.T) {
	h := newHarness(t)
	h.poll()
	before := h.storedHistoryID()
	h.gmail.Deliver(msg("f1", "INBOX"))
	h.gmail.Deliver(msg("f2", "INBOX"))
	h.fail = "f2"
	if err := h.feed().Poll(context.Background()); err == nil {
		t.Fatal("poll succeeded though the handler failed")
	}
	if got := h.storedHistoryID(); got != before {
		t.Errorf("history id moved to %q after a failed poll, want %q", got, before)
	}

	// A restart, then the handler works again: f1 is not offered twice.
	h.reopen()
	h.fail = ""
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"f1", "f2"}) {
		t.Errorf("emitted %v, want [f1 f2]", got)
	}
}

func TestStaleHistoryIDResetsWithoutOldMail(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("lost1", "INBOX"))
	h.gmail.Expire()
	h.poll()
	if got := h.emitted(); got != nil {
		t.Errorf("reset emitted %v", got)
	}
	if got := h.storedHistoryID(); got != h.gmail.HistoryID() {
		t.Errorf("after reset, stored = %q, want %q", got, h.gmail.HistoryID())
	}
	h.gmail.Deliver(msg("next1", "INBOX"))
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"next1"}) {
		t.Errorf("after reset emitted %v, want [next1]", got)
	}
}

func TestBacksOffOn429And5xxThenRecovers(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("b1", "INBOX"))
	h.gmail.FailNext(http.StatusTooManyRequests, http.StatusTooManyRequests, http.StatusServiceUnavailable)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f := h.feed()
	f.Interval, f.MinBackoff, f.MaxBackoff = time.Minute, time.Second, 3*time.Second
	var waits []time.Duration
	f.sleep = func(ctx context.Context, d time.Duration) error {
		waits = append(waits, d)
		if d == f.Interval {
			cancel() // the first normal wait: stop here
		}
		return ctx.Err()
	}
	f.Run(ctx)

	want := []time.Duration{time.Second, 2 * time.Second, 3 * time.Second, time.Minute}
	if !slices.Equal(waits, want) {
		t.Errorf("waits = %v, want %v", waits, want)
	}
	if got := h.emitted(); !slices.Equal(got, []string{"b1"}) {
		t.Errorf("emitted %v, want [b1]", got)
	}
}

func TestLogsCarryMessageIDsOnly(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("logged1", "INBOX"))
	h.gmail.Deliver(msg("logged2", "SENT"))
	h.poll()
	out := h.logs.String()
	if !strings.Contains(out, "logged1") {
		t.Errorf("logs do not name the message id:\n%s", out)
	}
	for _, s := range []string{"Grace", "grace.sender", "example.com", "plum", "Quarterly", "orchard"} {
		if strings.Contains(out, s) {
			t.Errorf("logs carry mail content %q:\n%s", s, out)
		}
	}
}

func TestKeepsFailingMessageIsSkippedAndLaterMailFlows(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("bad1", "INBOX"))
	h.gmail.Deliver(msg("good1", "INBOX"))
	h.fail = "bad1"
	for i := 1; i < DefaultMaxAttempts; i++ {
		if err := h.feed().Poll(context.Background()); err == nil {
			t.Fatalf("attempt %d: poll succeeded before the limit", i)
		}
		if got := h.emitted(); got != nil {
			t.Fatalf("attempt %d: emitted %v before the limit", i, got)
		}
	}
	h.poll() // the last attempt: bad1 is skipped, good1 goes through
	if got := h.emitted(); !slices.Equal(got, []string{"good1"}) {
		t.Fatalf("emitted %v, want [good1]", got)
	}
	if got := h.storedHistoryID(); got != h.gmail.HistoryID() {
		t.Errorf("stored history id = %q, want %q", got, h.gmail.HistoryID())
	}
	reason, ok, err := h.store.Skipped(context.Background(), "bad1")
	if err != nil || !ok || reason != "handler_error" {
		t.Errorf("Skipped(bad1) = %q, %v, %v", reason, ok, err)
	}

	h.reopen()
	h.gmail.Deliver(msg("next1", "INBOX"))
	h.fail = ""
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"good1", "next1"}) {
		t.Errorf("emitted %v, want [good1 next1]", got)
	}

	out := h.logs.String()
	if !strings.Contains(out, "bad1") || !strings.Contains(out, "handler_error") {
		t.Errorf("skip not logged with id and reason:\n%s", out)
	}
	for _, s := range []string{"Grace", "grace.sender", "example.com", "plum", "Quarterly", "orchard", "handler refused"} {
		if strings.Contains(out, s) {
			t.Errorf("logs carry %q:\n%s", s, out)
		}
	}
}

// The poll that skips bad1 must not store the history id, so that bad1 is
// listed again after a restart and only the skipped record keeps it back.
func TestSkippedMessageIsNotOfferedAgainAfterARestart(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("bad1", "INBOX"))
	h.gmail.Deliver(msg("late1", "INBOX"))
	h.fail = "bad1"
	before := h.storedHistoryID()
	f := h.feed()
	f.MaxAttempts = 2
	if err := f.Poll(context.Background()); err == nil {
		t.Fatal("first poll succeeded")
	}
	// history.list and bad1 pass; late1's messages.get is retryable, so the
	// poll ends before the history id is stored.
	h.gmail.FailNext(0, 0, http.StatusTooManyRequests)
	if err := f.Poll(context.Background()); !gmail.Retryable(err) {
		t.Fatalf("second poll: %v, want a retryable error", err)
	}
	if r, ok, _ := h.store.Skipped(context.Background(), "bad1"); !ok || r != "handler_error" {
		t.Fatalf("bad1 not skipped: %q, %v", r, ok)
	}
	if got := h.storedHistoryID(); got != before {
		t.Fatalf("history id moved to %q, want %q", got, before)
	}

	h.reopen()
	h.fail = "" // the handler would take bad1 now
	f = h.feed()
	f.MaxAttempts = 2
	if err := f.Poll(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := h.emitted(); !slices.Equal(got, []string{"late1"}) {
		t.Errorf("emitted %v, want [late1]", got)
	}
}

// A response body that breaks off mid-read is a network error, not a fault of
// the message, though gmail.Retryable does not class it.
type cutBody struct{ http.RoundTripper }

func (c cutBody) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := c.RoundTripper.RoundTrip(r)
	if err == nil && strings.Contains(r.URL.Path, "/messages/") {
		resp.Body.Close()
		resp.Body = io.NopCloser(io.MultiReader(strings.NewReader(`{"id":"cut1","labelIds":["INB`), errReader{}))
	}
	return resp, err
}

type errReader struct{}

func (errReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

func TestCutOffResponseNeverCountsTowardTheLimit(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("cut1", "INBOX"))
	hc := h.gmail.Server.Client()
	f := h.feed()
	f.Gmail = gmail.New(&http.Client{Transport: cutBody{hc.Transport}}, h.gmail.BaseURL(), gmailtest.Tokens{})
	for i := 0; i < 3*DefaultMaxAttempts; i++ {
		if err := f.Poll(context.Background()); err == nil {
			t.Fatal("poll succeeded on a cut-off response")
		}
	}
	if _, ok, _ := h.store.Skipped(context.Background(), "cut1"); ok {
		t.Fatal("a message was skipped on a cut-off response")
	}
	h.poll() // the network recovers
	if got := h.emitted(); !slices.Equal(got, []string{"cut1"}) {
		t.Errorf("emitted %v, want [cut1]", got)
	}
}

// doneCtx reports a cancelled context through Err only, so the store, which
// waits on Done, still works and only the feed's own check can tell.
type doneCtx struct{ context.Context }

func (doneCtx) Err() error { return context.Canceled }

func TestCancelledContextNeverCountsTowardTheLimit(t *testing.T) {
	h := newHarness(t)
	f := h.feed()
	f.MaxAttempts = 1
	f.defaults()
	// An error that does not wrap context.Canceled, while ctx is done.
	err := f.failed(doneCtx{context.Background()}, "c1", "handler_error", errors.New("interrupted"))
	if err == nil {
		t.Fatal("failed swallowed the error")
	}
	if _, ok, _ := h.store.Skipped(context.Background(), "c1"); ok {
		t.Error("skipped on a cancelled context")
	}
	if n, _ := h.store.RecordFailure(context.Background(), "c1", time.Now()); n != 1 {
		t.Errorf("an attempt was counted on a cancelled context: next count %d, want 1", n)
	}
}

func TestAttemptCountSurvivesARestart(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("bad1", "INBOX"))
	h.fail = "bad1"
	for i := 1; i < DefaultMaxAttempts; i++ {
		h.feed().Poll(context.Background())
		h.reopen()
	}
	h.poll() // the limit is reached across restarts
	if _, ok, _ := h.store.Skipped(context.Background(), "bad1"); !ok {
		t.Error("bad1 not skipped after the limit across restarts")
	}
}

func TestPermanentMetadataErrorIsSkipped(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("bad2", "INBOX"))
	h.gmail.Deliver(msg("good2", "INBOX"))
	f := h.feed()
	f.MaxAttempts = 2
	// A 0 lets history.list through; the 400 hits the first messages.get.
	h.gmail.FailNext(0, http.StatusBadRequest)
	if err := f.Poll(context.Background()); err == nil {
		t.Fatal("poll succeeded on a 400")
	}
	h.gmail.FailNext(0, http.StatusBadRequest)
	if err := f.Poll(context.Background()); err != nil {
		t.Fatalf("second poll: %v", err)
	}
	if got := h.emitted(); !slices.Equal(got, []string{"good2"}) {
		t.Errorf("emitted %v, want [good2]", got)
	}
	if r, ok, _ := h.store.Skipped(context.Background(), "bad2"); !ok || r != "metadata_error" {
		t.Errorf("Skipped(bad2) = %q, %v", r, ok)
	}
}

func TestRetryableErrorsNeverCountTowardTheLimit(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("slow1", "INBOX"))
	f := h.feed()
	f.MaxAttempts = 2
	for i := 0; i < 6; i++ {
		h.gmail.FailNext(0, http.StatusTooManyRequests) // on messages.get
		err := f.Poll(context.Background())
		if !gmail.Retryable(err) {
			t.Fatalf("poll %d: err = %v, want a retryable error", i, err)
		}
	}
	if _, ok, _ := h.store.Skipped(context.Background(), "slow1"); ok {
		t.Fatal("a message was skipped on retryable errors")
	}
	h.poll()
	if got := h.emitted(); !slices.Equal(got, []string{"slow1"}) {
		t.Errorf("emitted %v, want [slow1]", got)
	}
}

// flakyTokens serves the first call (history.list) and then fails like a
// session whose refresh hit a token endpoint that is down.
type flakyTokens struct{ calls int }

func (f *flakyTokens) AccessToken(ctx context.Context) (string, error) {
	f.calls++
	if f.calls%2 == 0 { // the messages.get after each history.list
		return "", errors.New("token endpoint answered 503")
	}
	return gmailtest.AccessToken, nil
}

func TestTokenSourceErrorNeverCountsTowardTheLimit(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(msg("tok1", "INBOX"))
	f := h.feed()
	f.Gmail = gmail.New(h.gmail.Server.Client(), h.gmail.BaseURL(), &flakyTokens{})
	for i := 0; i < 3*DefaultMaxAttempts; i++ {
		if err := f.Poll(context.Background()); err == nil {
			t.Fatal("poll succeeded without a token")
		}
	}
	if _, ok, _ := h.store.Skipped(context.Background(), "tok1"); ok {
		t.Fatal("a message was skipped on a token error")
	}
}

func TestTransientHandlerErrorNeverCountsTowardTheLimit(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(gmailtest.Message{ID: "tr1", LabelIDs: []string{"INBOX"}})
	f := h.feed()
	f.MaxAttempts = 1
	calls := 0
	f.Handle = func(context.Context, gmail.Message) error {
		calls++
		if calls <= 3 {
			return Transient(errors.New("store busy"))
		}
		return nil
	}
	for range 3 {
		err := f.Poll(context.Background())
		if !IsTransient(err) {
			t.Fatalf("poll = %v, want the transient error", err)
		}
	}
	if _, ok, _ := h.store.Skipped(context.Background(), "tr1"); ok {
		t.Fatal("a transient error skipped the message")
	}
	if err := f.Poll(context.Background()); err != nil {
		t.Fatal(err)
	}
	if done, _ := h.store.Emitted(context.Background(), "tr1"); !done {
		t.Error("the message was not handled once the error passed")
	}
	if Transient(nil) != nil {
		t.Error("Transient(nil) is not nil")
	}
}

func TestBackoffHandlerErrorBacksOffAndNeverCounts(t *testing.T) {
	h := newHarness(t)
	h.poll()
	h.gmail.Deliver(gmailtest.Message{ID: "bo1", LabelIDs: []string{"INBOX"}})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f := h.feed()
	f.MaxAttempts = 1
	f.Interval, f.MinBackoff, f.MaxBackoff = time.Minute, time.Second, 3*time.Second
	calls := 0
	f.Handle = func(context.Context, gmail.Message) error {
		calls++
		if calls <= 3 {
			return Backoff(errors.New("push service unreachable"))
		}
		return nil
	}
	var waits []time.Duration
	f.sleep = func(ctx context.Context, d time.Duration) error {
		waits = append(waits, d)
		if d == f.Interval {
			cancel()
		}
		return ctx.Err()
	}
	f.Run(ctx)
	if want := []time.Duration{time.Second, 2 * time.Second, 3 * time.Second, time.Minute}; !slices.Equal(waits, want) {
		t.Errorf("waits = %v, want %v", waits, want)
	}
	if done, _ := h.store.Emitted(context.Background(), "bo1"); !done {
		t.Error("the message was not handled once the error passed")
	}
	if !IsTransient(Backoff(errors.New("x"))) || Backoff(nil) != nil {
		t.Error("Backoff is not Transient, or Backoff(nil) is not nil")
	}
}

// Each way the feed can stop working on a message, after a try that claimed
// a push and failed in passing: the claim is kept while the feed may still
// try the message again, however old, and goes with the retention once the
// feed has finished a poll begun after it.
func TestClaimsAgeOutOnlyOnceTheFeedHasPassedTheMessage(t *testing.T) {
	const week = 7 * 24 * time.Hour
	for _, c := range []struct {
		name string
		exit func(h *harness) // what happens between the failed try and the next poll
		ok   func(m gmail.Message) error
		max  int  // MaxAttempts
		done bool // the next poll finishes the message
	}{
		{name: "handled", done: true},
		{name: "skipped", max: 1, ok: func(gmail.Message) error { return errors.New("refused") }, done: true},
		{name: "gone", exit: func(h *harness) { h.gmail.FailNext(0, http.StatusNotFound) }, done: true},
		{name: "out of the inbox", exit: func(h *harness) {
			if err := h.gmail.GmailClient().ModifyMessage(context.Background(), "m1", nil, []string{"INBOX"}); err != nil {
				h.t.Fatal(err)
			}
		}, done: true},
		{name: "history expired", exit: func(h *harness) { h.gmail.Expire() }, done: true},
		{name: "still retrying", ok: func(gmail.Message) error { return Backoff(errors.New("unavailable")) }},
	} {
		t.Run(c.name, func(t *testing.T) {
			ctx := context.Background()
			h := newHarness(t)
			clock := time.Unix(1_800_000_000, 0)
			tries := 0
			f := h.feed()
			f.now = func() time.Time { return clock }
			f.MaxAttempts = c.max
			f.Handle = func(ctx context.Context, m gmail.Message) error {
				tries++
				if tries == 1 {
					// The first try pushes to the phone and fails in passing.
					h.store.ClaimDelivery(ctx, m.ID, "phone", "sync", clock)
					return Backoff(errors.New("another device is unavailable"))
				}
				if c.ok != nil {
					return c.ok(m)
				}
				return nil
			}
			kept := func() bool {
				t.Helper()
				if err := h.store.PrunePushes(ctx, clock.Add(-week)); err != nil {
					t.Fatal(err)
				}
				free, _, err := h.store.ClaimDelivery(ctx, "m1", "phone", "sync", clock)
				if err != nil {
					t.Fatal(err)
				}
				if free {
					h.store.ReleaseDelivery(ctx, "m1", "phone", "sync")
				}
				return !free
			}
			if err := f.Poll(ctx); err != nil {
				t.Fatal(err)
			}
			h.gmail.Deliver(msg("m1", "INBOX"))
			clock = clock.Add(time.Minute)
			if err := f.Poll(ctx); !IsTransient(err) {
				t.Fatalf("first try: %v, want a passing failure", err)
			}
			// A month passes with the service stopped: another message's
			// prune must not take the claim before the feed is back to it.
			clock = clock.Add(30 * 24 * time.Hour)
			if !kept() {
				t.Fatal("the claim was pruned before the feed came back to the message")
			}
			if c.exit != nil {
				c.exit(h)
			}
			err := f.Poll(ctx)
			if c.done != (err == nil) {
				t.Fatalf("poll after a month: %v", err)
			}
			if got := kept(); got == c.done {
				t.Errorf("after the poll: claim kept %v, want %v", got, !c.done)
			}
		})
	}
}

// One injected clock: a poll finishes while it runs an hour fast, then it is
// set back. A try of m1 claims a push and fails in passing, and the feed
// retries m1 eight days later. The claim made on the first try must still be
// there, so the retry does not push to that device again; once the feed has
// finished m1, the claim goes with the next prune.
func TestRetryAfterAClockSetBackFindsItsClaim(t *testing.T) {
	ctx := context.Background()
	const week = 7 * 24 * time.Hour
	h := newHarness(t)
	real := time.Unix(1_800_000_000, 0)
	clock := real.Add(time.Hour)
	tries, retake := 0, false
	f := h.feed()
	f.now = func() time.Time { return clock }
	f.Handle = func(ctx context.Context, m gmail.Message) error {
		tries++
		took, _, err := h.store.ClaimDelivery(ctx, m.ID, "phone", "alert", clock)
		if err != nil {
			return Transient(err)
		}
		if tries == 1 {
			return Backoff(errors.New("another device is unavailable"))
		}
		retake = took
		return nil
	}
	// The first poll starts at the current history id; the second is a whole
	// poll, with no mail, and finishes on the fast clock.
	for range 2 {
		if err := f.Poll(ctx); err != nil {
			t.Fatal(err)
		}
	}
	clock = real // set back
	h.gmail.Deliver(msg("m1", "INBOX"))
	if err := f.Poll(ctx); !IsTransient(err) {
		t.Fatalf("first try: %v, want a passing failure", err)
	}
	clock = clock.Add(8 * 24 * time.Hour)
	// Another message's prune, while the feed is still on m1.
	if err := h.store.PrunePushes(ctx, clock.Add(-week)); err != nil {
		t.Fatal(err)
	}
	if err := f.Poll(ctx); err != nil {
		t.Fatalf("retry: %v", err)
	}
	if tries != 2 || retake {
		t.Fatalf("tries = %d, retry took the claim again = %v; want 2 tries and the first try's claim found", tries, retake)
	}
	if err := h.store.PrunePushes(ctx, clock.Add(-week)); err != nil {
		t.Fatal(err)
	}
	took, _, err := h.store.ClaimDelivery(ctx, "m1", "phone", "alert", clock)
	if err != nil || !took {
		t.Errorf("after the feed finished m1: claim free = %v, %v; want it pruned", took, err)
	}
}
