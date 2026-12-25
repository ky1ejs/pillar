package snooze

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"net/http"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/store"
	"github.com/ky1ejs/pillar/service/internal/token"
)

var start = time.Date(2026, 12, 8, 9, 0, 0, 0, time.UTC)

type alertCall struct {
	MessageID string
	ReturnAt  time.Time
	Arrival   bool
}

// alerts is a fake Alerter that records each call and answers with the
// queued errors, in order.
type alerts struct {
	mu    sync.Mutex
	calls []alertCall
	errs  []error
}

func (a *alerts) SnoozeAlert(_ context.Context, messageID string, at time.Time, arrival bool) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.calls = append(a.calls, alertCall{messageID, at, arrival})
	if len(a.errs) > 0 {
		err := a.errs[0]
		a.errs = a.errs[1:]
		return err
	}
	return nil
}

func (a *alerts) got() []alertCall {
	a.mu.Lock()
	defer a.mu.Unlock()
	return slices.Clone(a.calls)
}

type harness struct {
	t      *testing.T
	gmail  *gmailtest.Server
	store  *store.Store
	alerts *alerts
	logs   *bytes.Buffer
	s      *Scheduler

	mu  sync.Mutex
	now time.Time
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	h := &harness{t: t, gmail: gmailtest.New(t), store: st, alerts: &alerts{}, logs: &bytes.Buffer{}, now: start}
	h.s = h.scheduler()
	return h
}

// scheduler builds a scheduler on the harness's store, as a restart would.
func (h *harness) scheduler() *Scheduler {
	return &Scheduler{
		Gmail:   h.gmail.GmailClient(),
		Store:   h.store,
		Alert:   h.alerts,
		Log:     slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
		MaxWait: 24 * time.Hour,
		now:     h.clock,
	}
}

func (h *harness) clock() time.Time {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.now
}

func (h *harness) advance(d time.Duration) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.now = h.now.Add(d)
}

func (h *harness) snooze(thread string, at time.Time) {
	h.t.Helper()
	if err := h.s.Snooze(context.Background(), thread, at); err != nil {
		h.t.Fatal(err)
	}
}

func (h *harness) step() time.Duration {
	h.t.Helper()
	wait, err := h.s.Step(context.Background())
	if err != nil {
		h.t.Fatalf("step: %v", err)
	}
	return wait
}

func (h *harness) row(thread string) store.Snooze {
	h.t.Helper()
	z, _, err := h.store.GetSnooze(context.Background(), thread)
	if err != nil {
		h.t.Fatal(err)
	}
	return z
}

// deliver adds a thread of messages, the last one newest, all in the inbox
// as the app found them.
func (h *harness) deliver(thread string, ids ...string) {
	for _, id := range ids {
		h.gmail.Deliver(gmailtest.Message{ID: id, ThreadID: thread, LabelIDs: []string{"INBOX", "UNREAD"},
			Headers: []gmail.Header{{Name: "From", Value: "Robin <robin@example.com>"}, {Name: "Subject", Value: "Quince jam recipe"}}})
	}
}

// snoozedLabel returns the Snoozed label's id in the fake, or "".
func (h *harness) snoozedLabel() string {
	labels, _ := h.gmail.GmailClient().Labels(context.Background())
	for _, l := range labels {
		if l.Name == Label {
			return l.ID
		}
	}
	return ""
}

// modifies counts the thread modify requests the fake answered 200.
func (h *harness) modifies(thread string) int {
	n := 0
	for _, c := range h.gmail.Calls() {
		if c.Method == http.MethodPost && c.Path == "/gmail/v1/users/me/threads/"+thread+"/modify" {
			n++
		}
	}
	return n
}

func TestSnoozeLabelsTheThreadAndCreatesTheLabel(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("t1", start.Add(time.Hour))
	if got := h.row("t1"); got.State != store.SnoozePending {
		t.Fatalf("row = %+v, want pending", got)
	}
	if wait := h.step(); wait != time.Hour {
		t.Errorf("wait = %v, want the hour until the return", wait)
	}
	label := h.snoozedLabel()
	if label == "" {
		t.Fatal("the Snoozed label was not created")
	}
	if got := h.gmail.Labels("m1"); slices.Contains(got, "INBOX") || !slices.Contains(got, label) {
		t.Errorf("labels = %v, want Snoozed and not INBOX", got)
	}
	if got := h.row("t1"); got.State != store.SnoozeSnoozed {
		t.Errorf("row = %+v, want snoozed", got)
	}
	// A second snooze reuses the label.
	h.deliver("t2", "m2")
	h.snooze("t2", start.Add(2*time.Hour))
	h.step()
	if got := h.gmail.Labels("m2"); !slices.Contains(got, label) {
		t.Errorf("labels = %v", got)
	}
}

func TestReturnRemovesRecreatedSnoozedLabel(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	oldLabel := h.snoozedLabel()
	h.gmail.RenameLabel(oldLabel, "Old Snoozed")
	label, err := h.gmail.GmailClient().CreateLabel(context.Background(), Label)
	if err != nil {
		t.Fatal(err)
	}
	h.app("t1", []string{label.ID}, nil)
	h.advance(time.Hour)
	h.step()
	got := h.gmail.Labels("m1")
	if !slices.Contains(got, "INBOX") || !slices.Contains(got, oldLabel) || slices.Contains(got, label.ID) {
		t.Errorf("labels = %v, want INBOX and renamed %s without current %s", got, oldLabel, label.ID)
	}
}

func TestReturnsAtItsTimeAndAlertsOnceWithTheNewestMessage(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1", "m2")
	h.gmail.Deliver(gmailtest.Message{ID: "m3", ThreadID: "t1", LabelIDs: []string{"DRAFT"}})
	at := start.Add(time.Hour)
	h.snooze("t1", at)
	h.step()
	label := h.snoozedLabel()

	h.advance(59 * time.Minute)
	if wait := h.step(); wait != time.Minute {
		t.Errorf("wait = %v, want a minute", wait)
	}
	if len(h.alerts.got()) != 0 || slices.Contains(h.gmail.Labels("m1"), "INBOX") {
		t.Fatal("returned early")
	}

	h.advance(time.Minute)
	h.step()
	for _, m := range []string{"m1", "m2"} {
		if got := h.gmail.Labels(m); !slices.Contains(got, "INBOX") || slices.Contains(got, label) {
			t.Errorf("%s labels = %v, want INBOX and not Snoozed", m, got)
		}
	}
	if got := h.alerts.got(); !slices.Equal(got, []alertCall{{"m2", at, true}}) {
		t.Errorf("alerts = %v, want one for m2, the newest message that isn't a draft", got)
	}
	if got := h.row("t1"); got.State != store.SnoozeDone {
		t.Errorf("row = %+v, want done", got)
	}
	list, _ := h.s.List(context.Background())
	if len(list) != 0 {
		t.Errorf("list = %v, want empty", list)
	}
	// Nothing more happens.
	h.advance(time.Hour)
	h.step()
	if n := len(h.alerts.got()); n != 1 {
		t.Errorf("%d alerts, want 1", n)
	}
	if n := h.modifies("t1"); n != 2 {
		t.Errorf("%d modify calls, want 2 (snooze, return)", n)
	}
}

// FR-13: after downtime, every overdue snooze returns on start, before the
// scheduler first waits.
func TestOverdueSnoozesReturnOnStart(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "a1")
	h.deliver("t2", "b1")
	h.deliver("t3", "c1")
	h.snooze("t1", start.Add(time.Hour))
	h.snooze("t2", start.Add(2*time.Hour))
	h.snooze("t3", start.Add(5*time.Hour))
	h.step()

	// The service is down past two return times, then starts afresh.
	h.advance(3 * time.Hour)
	h.alerts = &alerts{}
	s := h.scheduler()
	ctx, cancel := context.WithCancel(context.Background())
	var waits []time.Duration
	s.after = func(d time.Duration) <-chan time.Time {
		waits = append(waits, d)
		cancel()
		return nil
	}
	s.Run(ctx)

	got := h.alerts.got()
	if len(got) != 2 || got[0].MessageID != "a1" || got[1].MessageID != "b1" {
		t.Errorf("alerts = %v, want a1 and b1", got)
	}
	if !slices.Contains(h.gmail.Labels("a1"), "INBOX") || !slices.Contains(h.gmail.Labels("b1"), "INBOX") || slices.Contains(h.gmail.Labels("c1"), "INBOX") {
		t.Error("the overdue threads are not back, or the later one is")
	}
	if !slices.Equal(waits, []time.Duration{2 * time.Hour}) {
		t.Errorf("waits = %v, want one until t3's return", waits)
	}
}

func TestARepeatIsOneSnoozeAndANewTimeReplaces(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	at := start.Add(time.Hour)
	h.snooze("t1", at)
	h.step()
	<-h.s.wakeCh()     // the first snooze's wake
	h.snooze("t1", at) // the outbox replays the request
	if got := h.row("t1"); got.State != store.SnoozeSnoozed {
		t.Errorf("a repeat changed the snooze: %+v", got)
	}
	select {
	case <-h.s.wakeCh():
		t.Error("a repeat woke the scheduler")
	default:
	}

	later := start.Add(2 * time.Hour)
	h.snooze("t1", later)
	if got := h.row("t1"); !got.ReturnAt.Equal(later) || got.State != store.SnoozePending {
		t.Errorf("row = %+v, want the new time, pending", got)
	}
	h.step()
	h.advance(time.Hour)
	h.step()
	if len(h.alerts.got()) != 0 {
		t.Fatal("returned at the old time")
	}
	h.advance(time.Hour)
	h.step()
	// A replay of the returned snooze's request, even past its time, is the
	// same snooze, not a second return.
	h.snooze("t1", later)
	h.step()
	if got := h.alerts.got(); len(got) != 1 || !got[0].ReturnAt.Equal(later) {
		t.Errorf("alerts = %v, want one, at the new time", got)
	}
	if n := h.modifies("t1"); n != 3 {
		t.Errorf("%d modify calls, want 3 (snooze, snooze again, return)", n)
	}
}

func TestCancelStopsTheReturnAndPutsTheThreadBack(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	label := h.snoozedLabel()
	if err := h.s.Cancel(context.Background(), "t1"); err != nil {
		t.Fatal(err)
	}
	if list, _ := h.s.List(context.Background()); len(list) != 1 || list[0].State != store.SnoozeCancelled {
		t.Errorf("list = %v, want cancellation owed", list)
	}
	h.step()
	if got := h.gmail.Labels("m1"); !slices.Contains(got, "INBOX") || slices.Contains(got, label) {
		t.Errorf("labels = %v, want back in the inbox", got)
	}
	h.advance(2 * time.Hour)
	h.step()
	if len(h.alerts.got()) != 0 || h.modifies("t1") != 2 {
		t.Errorf("a cancelled snooze returned: %d alerts, %d modifies", len(h.alerts.got()), h.modifies("t1"))
	}
	if _, ok, _ := h.store.GetSnooze(context.Background(), "t1"); ok {
		t.Error("row kept")
	}
}

// A thread deleted in Gmail drops its snooze, whether it is still to be
// labelled or due to return, and Gmail isn't asked again.
func TestDeletedThreadDropsTheRow(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("gone1", start.Add(time.Hour))  // to be labelled
	h.snooze("gone2", start.Add(-time.Hour)) // due
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	for _, id := range []string{"gone1", "gone2"} {
		if _, ok, _ := h.store.GetSnooze(context.Background(), id); ok {
			t.Errorf("%s kept", id)
		}
	}
	calls := len(h.gmail.Calls())
	h.advance(30 * time.Minute)
	h.step()
	if n := len(h.gmail.Calls()); n != calls {
		t.Errorf("Gmail asked %d more times", n-calls)
	}
	if !strings.Contains(h.logs.String(), "gone from Gmail") {
		t.Error("no log of the drop")
	}
}

// A passing Gmail failure at the return keeps the row and backs off; the
// retry applies the return once and alerts once.
func TestGmailFailureRetriesAndAppliesOnce(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	h.advance(time.Hour)
	h.gmail.FailNext(http.StatusServiceUnavailable, 0, 0, http.StatusTooManyRequests)

	ctx, cancel := context.WithCancel(context.Background())
	var waits []time.Duration
	h.s.MinBackoff, h.s.MaxBackoff = time.Second, time.Minute
	h.s.after = func(d time.Duration) <-chan time.Time {
		waits = append(waits, d)
		if len(h.alerts.got()) > 0 {
			cancel()
			return nil
		}
		c := make(chan time.Time, 1)
		c <- time.Time{}
		return c
	}
	h.s.Run(ctx)

	if !slices.Equal(waits, []time.Duration{time.Second, 2 * time.Second, 24 * time.Hour}) {
		t.Errorf("waits = %v, want two backoffs, then idle", waits)
	}
	if got := h.alerts.got(); len(got) != 1 {
		t.Errorf("alerts = %v, want one", got)
	}
	if n := h.modifies("t1"); n != 3 { // snooze, the 429, the return
		t.Errorf("%d modify requests, want 3", n)
	}
	if got := h.row("t1"); got.State != store.SnoozeDone {
		t.Errorf("row = %+v", got)
	}
}

// Gmail refusing one snooze's change outright (a 400 or a plain 403) neither
// drops it, nor holds up the others, nor retries it hot: it waits on its own,
// doubling, and goes through once Gmail takes it.
func TestRefusedChangeWaitsOnItsOwn(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "a1")
	h.deliver("t2", "b1")
	h.snooze("t1", start.Add(time.Hour))
	h.snooze("t2", start.Add(time.Hour))
	h.step()
	h.advance(time.Hour)
	// t1: thread and label lookups pass, the modify is refused. t2 goes through.
	h.gmail.FailNext(0, 0, http.StatusBadRequest)
	h.s.MinBackoff = time.Minute
	if wait := h.step(); wait != time.Minute {
		t.Errorf("wait = %v, want t1's minute", wait)
	}
	if got := h.alerts.got(); len(got) != 1 || got[0].MessageID != "b1" {
		t.Errorf("alerts = %v, want b1's alone", got)
	}
	if got := h.row("t1"); got.State != store.SnoozeSnoozed {
		t.Fatalf("t1 = %+v, want kept", got)
	}
	if !strings.Contains(h.logs.String(), "Gmail refused a snooze") {
		t.Error("no error log")
	}
	calls := len(h.gmail.Calls())
	h.advance(30 * time.Second)
	if wait := h.step(); wait != 30*time.Second || len(h.gmail.Calls()) != calls {
		t.Errorf("retried inside its wait (wait %v)", wait)
	}
	h.gmail.FailNext(0, 0, http.StatusForbidden)
	h.advance(30 * time.Second)
	if wait := h.step(); wait != 2*time.Minute {
		t.Errorf("wait = %v, want the doubled two minutes", wait)
	}
	h.advance(2 * time.Minute)
	h.step()
	if got := h.alerts.got(); len(got) != 2 || got[1].MessageID != "a1" {
		t.Errorf("alerts = %v, want a1's at last", got)
	}
}

// While signed out the scheduler makes no request and waits, without an
// error loop, for a sign-in or MaxWait.
func TestSignedOutIdles(t *testing.T) {
	h := newHarness(t)
	h.snooze("t1", start.Add(-time.Minute))
	h.s.Gmail = gmail.New(h.gmail.Client(), h.gmail.BaseURL(), token.None{})
	if _, err := h.s.Step(context.Background()); !errors.Is(err, token.ErrSignedOut) {
		t.Fatalf("err = %v, want signed out", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	waited := 0
	h.s.WaitSignIn = func(wctx context.Context) error {
		if dl, ok := wctx.Deadline(); !ok || dl.Sub(time.Now()) > h.s.MaxWait {
			t.Errorf("wait has no MaxWait deadline")
		}
		if waited++; waited == 3 {
			cancel()
		}
		return nil
	}
	h.s.Run(ctx)
	if len(h.gmail.Calls()) != 0 {
		t.Errorf("Gmail asked while signed out: %v", h.gmail.Calls())
	}
	if got := h.row("t1"); got.State != store.SnoozePending {
		t.Errorf("row = %+v, want kept", got)
	}
	if strings.Contains(h.logs.String(), `"level":"WARN"`) || strings.Contains(h.logs.String(), `"level":"ERROR"`) {
		t.Errorf("signed out logged as a failure:\n%s", h.logs)
	}
}

// A passing alert failure keeps the snooze returned and retries the alert
// alone, never Gmail; a refused alert is given up and logged.
func TestAlertFailures(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "a1")
	h.deliver("t2", "b1")
	h.app("t1", nil, []string{"INBOX"}) // the app took it out
	h.snooze("t1", start.Add(-time.Minute))
	h.alerts.errs = []error{feed.Backoff(errors.New("APNs busy"))}
	if _, err := h.s.Step(context.Background()); !feed.IsTransient(err) {
		t.Fatalf("err = %v, want the passing alert failure", err)
	}
	if got := h.row("t1"); got.State != store.SnoozeReturned || got.MessageID != "a1" {
		t.Fatalf("row = %+v, want returned with a1", got)
	}
	if list, _ := h.s.List(context.Background()); len(list) != 1 || list[0].State != store.SnoozeReturned {
		t.Errorf("list = %v, want return alert owed", list)
	}
	calls := len(h.gmail.Calls())
	h.step()
	if n := len(h.gmail.Calls()); n != calls {
		t.Errorf("the alert's retry asked Gmail %d times", n-calls)
	}
	if got := h.row("t1"); got.State != store.SnoozeDone || len(h.alerts.got()) != 2 {
		t.Errorf("row = %+v after %d alert calls", got, len(h.alerts.got()))
	}

	h.app("t2", nil, []string{"INBOX"}) // the app took it out
	h.snooze("t2", start.Add(-time.Minute))
	h.alerts.errs = []error{errors.New("PayloadTooLarge")}
	h.step()
	if got := h.row("t2"); got.State != store.SnoozeDone {
		t.Errorf("row = %+v, want done", got)
	}
	if !strings.Contains(h.logs.String(), "without an alert") {
		t.Error("the lost alert isn't logged")
	}
}

// onModify runs do once, just as the scheduler's next modify of thread goes
// out to Gmail: an endpoint call that lands while Gmail is being asked.
func (h *harness) onModify(thread string, do func()) {
	base := h.gmail.Client().Transport
	var once sync.Once
	hc := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/threads/"+thread+"/modify") {
			once.Do(do)
		}
		return base.RoundTrip(r)
	})}
	h.s.Gmail = gmail.New(hc, h.gmail.BaseURL(), gmailtest.Tokens{})
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func (h *harness) cancel(thread string) {
	h.t.Helper()
	if err := h.s.Cancel(context.Background(), thread); err != nil {
		h.t.Fatal(err)
	}
}

// app is the app's own label change on a thread, straight to Gmail.
func (h *harness) app(thread string, add, remove []string) {
	h.t.Helper()
	if err := h.gmail.GmailClient().ModifyThread(context.Background(), thread, add, remove); err != nil {
		h.t.Fatal(err)
	}
}

func (h *harness) inInbox(id string) bool {
	got := h.gmail.Labels(id)
	return slices.Contains(got, "INBOX") && !slices.Contains(got, h.snoozedLabel())
}

// The review's order of events: the app snoozes, the app's undo puts the
// thread back in Gmail, the service's FR-11 apply runs, then the DELETE
// lands. The cancel puts the thread back again; it is never stranded.
func TestUndoBeforeTheApplyAndCancelAfterItLeavesTheThreadInTheInbox(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.app("t1", nil, []string{"INBOX"})
	h.snooze("t1", start.Add(time.Hour))
	h.app("t1", []string{"INBOX"}, nil)
	h.step() // the apply: out of the inbox again
	if h.inInbox("m1") {
		t.Fatal("the apply didn't run")
	}
	h.cancel("t1")
	h.step()
	h.advance(48 * time.Hour)
	h.step()
	if !h.inInbox("m1") || len(h.alerts.got()) != 0 {
		t.Errorf("labels = %v, alerts = %v; want in the inbox, no alert", h.gmail.Labels("m1"), h.alerts.got())
	}
	if _, ok, _ := h.store.GetSnooze(context.Background(), "t1"); ok {
		t.Error("row kept")
	}
}

// Endpoint calls that land while Gmail is asked to change the same thread run
// after it, on the next step, and the latest call wins.
func TestCallsDuringAGmailCallRunAfterIt(t *testing.T) {
	ctx := context.Background()
	t.Run("cancel during the apply", func(t *testing.T) {
		h := newHarness(t)
		h.deliver("t1", "m1")
		h.snooze("t1", start.Add(time.Hour))
		h.onModify("t1", func() { h.cancel("t1") })
		h.step()
		h.step()
		if !h.inInbox("m1") {
			t.Errorf("labels = %v, want back in the inbox", h.gmail.Labels("m1"))
		}
		if _, ok, _ := h.store.GetSnooze(ctx, "t1"); ok {
			t.Error("row kept")
		}
	})
	t.Run("new time during the apply", func(t *testing.T) {
		h := newHarness(t)
		h.deliver("t1", "m1")
		later := start.Add(2 * time.Hour)
		h.snooze("t1", start.Add(time.Hour))
		h.onModify("t1", func() { h.snooze("t1", later) })
		h.step()
		if got := h.row("t1"); got.State != store.SnoozePending || !got.ReturnAt.Equal(later) {
			t.Fatalf("row = %+v, want the new time, pending", got)
		}
		h.step()
		h.advance(time.Hour)
		h.step()
		if len(h.alerts.got()) != 0 || h.inInbox("m1") {
			t.Fatal("returned at the old time")
		}
		h.advance(time.Hour)
		h.step()
		if got := h.alerts.got(); len(got) != 1 || !got[0].ReturnAt.Equal(later) {
			t.Errorf("alerts = %v", got)
		}
	})
	t.Run("cancel during the return", func(t *testing.T) {
		h := newHarness(t)
		h.deliver("t1", "m1")
		h.snooze("t1", start.Add(time.Hour))
		h.step()
		h.advance(time.Hour)
		h.onModify("t1", func() { h.cancel("t1") })
		h.step()
		h.step()
		if !h.inInbox("m1") || len(h.alerts.got()) != 0 {
			t.Errorf("labels = %v, alerts = %v; want back, no alert", h.gmail.Labels("m1"), h.alerts.got())
		}
		if _, ok, _ := h.store.GetSnooze(ctx, "t1"); ok {
			t.Error("row kept")
		}
	})
	t.Run("new time during the return", func(t *testing.T) {
		h := newHarness(t)
		h.deliver("t1", "m1")
		later := start.Add(3 * time.Hour)
		h.snooze("t1", start.Add(time.Hour))
		h.step()
		h.advance(time.Hour)
		h.onModify("t1", func() { h.snooze("t1", later) })
		h.step() // returned, but the row now says snooze again: no alert
		if len(h.alerts.got()) != 0 {
			t.Fatalf("alerts = %v", h.alerts.got())
		}
		h.step() // the new snooze takes it out again
		if h.inInbox("m1") {
			t.Error("the new time lost")
		}
		h.advance(2 * time.Hour)
		h.step()
		if got := h.alerts.got(); len(got) != 1 || !got[0].ReturnAt.Equal(later) {
			t.Errorf("alerts = %v, want one at the new time", got)
		}
	})
	t.Run("snooze again during the cancel", func(t *testing.T) {
		h := newHarness(t)
		h.deliver("t1", "m1")
		at := start.Add(time.Hour)
		h.snooze("t1", at)
		h.step()
		h.cancel("t1")
		h.onModify("t1", func() { h.snooze("t1", at) }) // the same time again
		h.step()                                        // the cancel puts it back
		if got := h.row("t1"); got.State != store.SnoozePending {
			t.Fatalf("row = %+v, want the new snooze pending", got)
		}
		h.step() // the new snooze takes it out again
		if h.inInbox("m1") {
			t.Error("the snooze after the cancel lost")
		}
		h.advance(time.Hour)
		h.step()
		if !h.inInbox("m1") || len(h.alerts.got()) != 1 {
			t.Errorf("alerts = %v", h.alerts.got())
		}
	})
}

// A cancel owed when the return time has passed cancels: the thread goes
// back with no alert. A passing failure keeps the cancel owed, and a restart
// carries it out.
func TestCancelOwedOutlivesFailuresAndRestarts(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	h.advance(2 * time.Hour)
	h.cancel("t1")
	h.gmail.FailNext(http.StatusServiceUnavailable)
	if _, err := h.s.Step(context.Background()); !gmail.Retryable(err) {
		t.Fatalf("err = %v, want the 503", err)
	}
	if got := h.row("t1"); got.State != store.SnoozeCancelled {
		t.Fatalf("row = %+v, want the cancel still owed", got)
	}
	h.s = h.scheduler() // a restart
	h.step()
	if !h.inInbox("m1") || len(h.alerts.got()) != 0 {
		t.Errorf("labels = %v, alerts = %v", h.gmail.Labels("m1"), h.alerts.got())
	}
}

// A cancel for a thread with no snooze rescues it if it carries Snoozed, and
// leaves it alone if not, so a late DELETE never un-archives a thread.
func TestCancelWithNoSnooze(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.deliver("t2", "m2")
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	label := h.snoozedLabel()
	h.store.DropSnooze(context.Background(), h.row("t1")) // stranded: labelled, no row
	h.app("t2", nil, []string{"INBOX"})                   // archived
	h.cancel("t1")
	h.cancel("t2")
	h.cancel("gone")
	h.step()
	if !h.inInbox("m1") {
		t.Errorf("t1 labels = %v, want rescued", h.gmail.Labels("m1"))
	}
	if got := h.gmail.Labels("m2"); slices.Contains(got, "INBOX") || slices.Contains(got, label) {
		t.Errorf("t2 labels = %v, want left archived", got)
	}
	if rows, _ := h.store.Snoozes(context.Background()); len(rows) != 0 {
		t.Errorf("rows = %+v", rows)
	}

	// With no Snoozed label in Gmail at all, a cancel makes none.
	h2 := newHarness(t)
	h2.deliver("t3", "m3")
	h2.cancel("t3")
	h2.step()
	if h2.snoozedLabel() != "" || h2.modifies("t3") != 0 {
		t.Error("a cancel made the label or touched the thread")
	}
}

// The return alerts for the newest message the user didn't send; a thread of
// the user's own messages alone returns without an alert.
func TestReturnAlertSkipsTheUsersOwnMail(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "a1")
	h.gmail.Deliver(gmailtest.Message{ID: "a2", ThreadID: "t1", LabelIDs: []string{"SENT"}})
	h.gmail.Deliver(gmailtest.Message{ID: "b1", ThreadID: "t2", LabelIDs: []string{"SENT"}})
	h.app("t1", nil, []string{"INBOX"}) // the app took it out
	h.snooze("t1", start.Add(-time.Minute))
	h.app("t2", nil, []string{"INBOX"}) // the app took it out
	h.snooze("t2", start.Add(-time.Minute))
	h.step()
	if got := h.alerts.got(); len(got) != 1 || got[0].MessageID != "a1" {
		t.Errorf("alerts = %v, want a1's alone", got)
	}
	if !slices.Contains(h.gmail.Labels("b1"), "INBOX") || h.row("t2").State != store.SnoozeDone {
		t.Errorf("t2 not returned: %v, %+v", h.gmail.Labels("b1"), h.row("t2"))
	}
}

// Run sleeps until the next return time and wakes at once for a new snooze.
func TestRunWakesForANewSnooze(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	waits := make(chan time.Duration)
	fire := make(chan time.Time)
	h.s.after = func(d time.Duration) <-chan time.Time {
		waits <- d
		return fire
	}
	done := make(chan struct{})
	go func() { h.s.Run(ctx); close(done) }()
	if d := <-waits; d != 24*time.Hour {
		t.Errorf("idle wait = %v", d)
	}
	h.snooze("t1", start.Add(time.Hour)) // wakes it
	if d := <-waits; d != time.Hour {
		t.Errorf("wait = %v, want an hour", d)
	}
	if slices.Contains(h.gmail.Labels("m1"), "INBOX") {
		t.Error("not labelled before sleeping")
	}
	h.advance(time.Hour)
	fire <- time.Time{}
	<-waits
	if len(h.alerts.got()) != 1 {
		t.Errorf("alerts = %v", h.alerts.got())
	}
	cancel()
	<-done
}

func TestLogsCarryIdsOnly(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.app("t1", nil, []string{"INBOX"}) // the app took it out
	h.snooze("t1", start.Add(-time.Minute))
	h.step()
	for _, s := range []string{"robin@example.com", "Quince"} {
		if strings.Contains(h.logs.String(), s) {
			t.Errorf("logs hold %q", s)
		}
	}
	if !strings.Contains(h.logs.String(), `"thread_id":"t1"`) {
		t.Errorf("logs:\n%s", h.logs)
	}
}

// Gmail accepts the return but its answer is lost, then the process
// restarts: the retry finds every message in the inbox, and still alerts
// once, for the message chosen before Gmail was asked.
func TestRestartAfterGmailAcceptedTheReturnAlertsOnce(t *testing.T) {
	h := newHarness(t)
	h.deliver("t1", "m1")
	h.snooze("t1", start.Add(time.Hour))
	h.step()
	h.advance(time.Hour)
	base := h.gmail.Client().Transport
	lost := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		resp, err := base.RoundTrip(r)
		if err == nil && r.Method == http.MethodPost {
			resp.Body.Close()
			return nil, errors.New("connection reset")
		}
		return resp, err
	})}
	h.s.Gmail = gmail.New(lost, h.gmail.BaseURL(), gmailtest.Tokens{})
	if _, err := h.s.Step(context.Background()); !gmail.Retryable(err) {
		t.Fatalf("err = %v, want the lost answer", err)
	}
	if !h.inInbox("m1") || h.row("t1").State != store.SnoozeSnoozed {
		t.Fatalf("labels = %v, row = %+v; want Gmail changed, the row not", h.gmail.Labels("m1"), h.row("t1"))
	}
	h.s = h.scheduler()
	h.step()
	if got := h.alerts.got(); len(got) != 1 || got[0].MessageID != "m1" {
		t.Errorf("alerts = %v, want one for m1", got)
	}
}

// The return never alerts for a message the user threw away: a newest
// message in the bin or in spam is passed over for the one before it.
func TestReturnAlertSkipsTrashAndSpam(t *testing.T) {
	h := newHarness(t)
	for _, c := range []struct{ thread, keep, drop, label string }{{"t1", "a1", "a2", "TRASH"}, {"t2", "b1", "b2", "SPAM"}} {
		h.deliver(c.thread, c.keep)
		h.gmail.Deliver(gmailtest.Message{ID: c.drop, ThreadID: c.thread, LabelIDs: []string{c.label}})
		h.app(c.thread, nil, []string{"INBOX"})
		h.snooze(c.thread, start.Add(-time.Minute))
	}
	h.step()
	got := h.alerts.got()
	if len(got) != 2 || got[0].MessageID != "a1" || got[1].MessageID != "b1" {
		t.Errorf("alerts = %v, want a1 and b1", got)
	}
}
