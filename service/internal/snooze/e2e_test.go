package snooze

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/apns/apnstest"
	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/notify"
	"github.com/ky1ejs/pillar/service/internal/rules"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// e2e is the scheduler wired to the real change feed, rules and notifier,
// against the fake Gmail and the fake APNs, with one device registered and
// vip@example.com on the VIP list.
type e2e struct {
	t    *testing.T
	h    *harness
	gm   *gmail.Client
	nt   *notify.Notifier
	fd   *feed.Feed
	apns *apnstest.Server
}

func newE2E(t *testing.T) (*harness, *e2e) {
	ctx := context.Background()
	h := newHarness(t)
	h.now = time.Now().UTC().Truncate(time.Second) // the feed prunes by the real clock
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "vip.md"), []byte("- vip@example.com\n"), 0o600)
	log := slog.New(slog.NewJSONHandler(h.logs, nil))
	key, _ := apnstest.Key(t)
	fakeAPNs := apnstest.New(t, &key.PublicKey)
	h.store.PutDevice(ctx, store.Device{ID: "phone", Token: strings.Repeat("5a", 32), Env: "sandbox"}, h.now)
	gm := h.gmail.GmailClient()
	nt := &notify.Notifier{
		Rules: &rules.Rules{Gmail: gm, Store: h.store, VIP: rules.NewVIPList(filepath.Join(dir, "vip.md"), log), Log: log},
		Store: h.store,
		APNs:  fakeAPNs.Client(apns.NewSigner(key, apnstest.KeyID, apnstest.TeamID), apns.DefaultTopic),
		Log:   log,
	}
	h.s.Alert = nt
	return h, &e2e{t: t, h: h, gm: gm, nt: nt, apns: fakeAPNs,
		fd: &feed.Feed{Gmail: gm, Store: h.store, Handle: nt.Handle, Log: log}}
}

func (e *e2e) poll() {
	e.t.Helper()
	if err := e.fd.Poll(context.Background()); err != nil {
		e.t.Fatal(err)
	}
}

func (e *e2e) vip(id, thread string) {
	e.h.gmail.Deliver(gmailtest.Message{ID: id, ThreadID: thread, LabelIDs: []string{"INBOX", "UNREAD"}, Headers: []gmail.Header{
		{Name: "From", Value: "Val Important <vip@example.com>"}, {Name: "Subject", Value: "Allotment rota"}}})
}

// appSnoozes is the app's snooze: INBOX off in Gmail, then the PUT.
func (e *e2e) appSnoozes(thread string, at time.Time) {
	e.t.Helper()
	if err := e.gm.ModifyThread(context.Background(), thread, nil, []string{"INBOX"}); err != nil {
		e.t.Fatal(err)
	}
	e.h.snooze(thread, at)
}

// alerts returns each alert APNs took, as message id and level.
func (e *e2e) alerts() []string {
	var out []string
	for _, p := range e.apns.Accepted("alert") {
		var payload struct {
			APS struct {
				Level string `json:"interruption-level"`
			} `json:"aps"`
			MessageID string `json:"message_id"`
		}
		json.Unmarshal(p.Payload, &payload)
		out = append(out, payload.MessageID+":"+payload.APS.Level)
	}
	return out
}

// onRead runs do once, just before the feed's read of message id goes out:
// after the feed has checked that it hasn't handled the message.
func (e *e2e) onRead(id string, do func()) {
	base := e.h.gmail.Client().Transport
	var once sync.Once
	hc := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/messages/"+id) {
			once.Do(do)
		}
		return base.RoundTrip(r)
	})}
	e.fd.Gmail = gmail.New(hc, e.h.gmail.BaseURL(), gmailtest.Tokens{})
}

// alertsDuring is the snooze's alerter, wrapping the notifier, that runs do
// just before the return's alert goes to the notifier.
type alertsDuring struct {
	next Alerter
	do   func()
}

func (a alertsDuring) SnoozeAlert(ctx context.Context, id string, at time.Time, arrival bool) error {
	a.do()
	return a.next.SnoozeAlert(ctx, id, at, arrival)
}

// The review's race: the feed has checked that it hasn't handled b1, and
// while its read of b1 is on the wire the return marks b1, Gmail accepts the
// return and the return alerts. The feed's read then finds b1 in the inbox and
// the rules pass it, but the arrival alert is claimed: one alert.
func TestReturnDuringTheFeedsReadAlertsOnce(t *testing.T) {
	h, e := newE2E(t)
	e.poll()
	e.vip("b1", "tb")
	e.appSnoozes("tb", h.now.Add(time.Hour))
	h.step()
	h.advance(time.Hour)
	e.onRead("b1", func() { h.step() })
	e.poll()
	if got := e.alerts(); !slices.Equal(got, []string{"b1:active"}) {
		t.Errorf("alerts = %v, want one, the return's", got)
	}
	if n := len(e.apns.Accepted("background")); n != 1 {
		t.Errorf("%d sync pushes, want the feed's one", n)
	}
}

// The mirror image: the return has chosen x1 and Gmail has accepted it, and
// before the return's alert goes out the feed, which checked x1 before the
// return marked it, reads x1 in the inbox and alerts through the rules. The
// return's alert then finds the claim: one alert, the rules'.
func TestFeedDuringTheReturnsAlertAlertsOnce(t *testing.T) {
	h, e := newE2E(t)
	e.poll()
	e.vip("x1", "tx")
	e.appSnoozes("tx", h.now.Add(time.Hour))
	h.step()
	h.advance(time.Hour)

	atRead, readGo, polled := make(chan struct{}), make(chan struct{}), make(chan error)
	e.onRead("x1", func() { close(atRead); <-readGo })
	go func() { polled <- e.fd.Poll(context.Background()) }()
	<-atRead // the feed has checked x1 and is about to read it
	h.s.Alert = alertsDuring{next: e.nt, do: func() {
		close(readGo)
		if err := <-polled; err != nil {
			t.Error(err)
		}
	}}
	h.step()
	if got := e.alerts(); !slices.Equal(got, []string{"x1:time-sensitive"}) {
		t.Errorf("alerts = %v, want one, the rules'", got)
	}
	if got := h.row("tx"); got.State != store.SnoozeDone {
		t.Errorf("row = %+v, want done", got)
	}
}

// TestSnoozeWithTheFeedAlertsOncePerEvent runs the app's snooze, the
// scheduler, the change feed, the rules and the notifier together against the
// fake Gmail and the fake APNs. A VIP's mail alerts when it arrives; the
// app's snooze (INBOX removed) and the return (INBOX added) never alert
// through the feed; the return alerts once. Mail snoozed before the feed
// reached it alerts once in all, at the return, not again through the feed.
func TestSnoozeWithTheFeedAlertsOncePerEvent(t *testing.T) {
	ctx := context.Background()
	h, e := newE2E(t)
	poll, vip, appSnoozes, alerts := e.poll, e.vip, e.appSnoozes, e.alerts

	poll() // stores the history id
	// 1. The feed alerts on arrival; the snooze and the return add nothing
	// through it, and the return alerts once.
	vip("a1", "ta")
	poll()
	appSnoozes("ta", h.now.Add(time.Hour))
	h.step()
	poll()
	h.advance(time.Hour)
	h.step()
	poll()
	h.step()
	poll()
	if got := alerts(); !slices.Equal(got, []string{"a1:time-sensitive", "a1:active"}) {
		t.Fatalf("alerts = %v, want the arrival's and the return's", got)
	}

	// 2. Snoozed before the feed reached it: one alert in all, at the return.
	vip("b1", "tb")
	appSnoozes("tb", h.now.Add(time.Hour))
	h.step()
	h.advance(time.Hour)
	h.step()
	poll()
	poll()
	if got := alerts()[2:]; !slices.Equal(got, []string{"b1:active"}) {
		t.Errorf("alerts = %v, want b1's return alone", got)
	}
	if !slices.Contains(h.gmail.Labels("b1"), "INBOX") {
		t.Error("b1 not back in the inbox")
	}

	// 3. The feed reads it while it is snoozed (out of the inbox, so no
	// alert), then it returns: one alert, the return's.
	vip("c1", "tc")
	appSnoozes("tc", h.now.Add(time.Hour))
	poll()
	h.step()
	h.advance(time.Hour)
	h.step()
	poll()
	if got := alerts()[3:]; !slices.Equal(got, []string{"c1:active"}) {
		t.Errorf("alerts = %v, want c1's return alone", got)
	}

	// 4. The review's first probe: a VIP reply lands in the snoozed thread
	// (with INBOX, as Gmail delivers it; the older message stays out) 10 s
	// before the return. The rules decide the reply; the return alerts for
	// the message it brings back.
	vip("d1", "td")
	poll()
	appSnoozes("td", h.now.Add(time.Hour))
	h.step()
	h.advance(time.Hour - 10*time.Second)
	vip("d2", "td")
	h.advance(10 * time.Second)
	h.step()
	poll()
	if got := alerts()[4:]; !slices.Equal(got, []string{"d1:time-sensitive", "d1:active", "d2:time-sensitive"}) {
		t.Errorf("alerts = %v, want d1's arrival and return, and d2 decided by the rules", got)
	}

	// 5. The review's second probe: a VIP reply lands at the return time,
	// Gmail refuses the return, then the snooze is cancelled. The reply
	// still alerts, through the rules.
	vip("e1", "te")
	poll()
	appSnoozes("te", h.now.Add(time.Hour))
	h.step()
	h.advance(time.Hour)
	vip("e2", "te")
	h.gmail.FailNext(0, 0, http.StatusBadRequest) // thread and label lookups pass, the modify is refused
	h.step()
	poll()
	h.s.Cancel(ctx, "te")
	h.step()
	poll()
	if got := alerts()[7:]; !slices.Equal(got, []string{"e1:time-sensitive", "e2:time-sensitive"}) {
		t.Errorf("alerts = %v, want e1's arrival and e2 decided by the rules", got)
	}
	if !slices.Contains(h.gmail.Labels("e1"), "INBOX") {
		t.Error("the cancel didn't put e1 back")
	}

	list, _ := h.store.NotifiedSince(ctx, h.now.Add(-24*time.Hour))
	var listed []string
	for _, n := range list {
		listed = append(listed, n.MessageID+":"+n.Reason)
	}
	slices.Sort(listed)
	if !slices.Equal(listed, []string{"a1:vip", "b1:snooze", "c1:snooze", "d1:vip", "d2:vip", "e1:vip", "e2:vip"}) {
		t.Errorf("notified = %v", listed)
	}
}
