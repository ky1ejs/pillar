package feed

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
	if got := h.storedHistoryID(); got != h.gmail.HistoryID() {
		t.Errorf("stored history id = %q, want %q", got, h.gmail.HistoryID())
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
