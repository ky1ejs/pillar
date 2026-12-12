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

// TestSnoozeWithTheFeedAlertsOncePerEvent runs the app's snooze, the
// scheduler, the change feed, the rules and the notifier together against the
// fake Gmail and the fake APNs. A VIP's mail alerts when it arrives; the
// app's snooze (INBOX removed) and the return (INBOX added) never alert
// through the feed; the return alerts once. Mail snoozed before the feed
// reached it alerts once in all, at the return, not again through the feed.
func TestSnoozeWithTheFeedAlertsOncePerEvent(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	h.now = time.Now().UTC().Truncate(time.Second) // the feed prunes by the real clock
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "vip.md"), []byte("- vip@example.com\n"), 0o600)
	log := slog.New(slog.NewJSONHandler(h.logs, nil))
	key, _ := apnstest.Key(t)
	fakeAPNs := apnstest.New(t, &key.PublicKey)
	device := strings.Repeat("5a", 32)
	h.store.PutDevice(ctx, store.Device{ID: "phone", Token: device, Env: "sandbox"}, h.now)
	gm := h.gmail.GmailClient()
	nt := &notify.Notifier{
		Rules: &rules.Rules{Gmail: gm, Store: h.store, VIP: rules.NewVIPList(filepath.Join(dir, "vip.md"), log), Log: log},
		Store: h.store,
		APNs:  fakeAPNs.Client(apns.NewSigner(key, apnstest.KeyID, apnstest.TeamID), apns.DefaultTopic),
		Log:   log,
	}
	fd := &feed.Feed{Gmail: gm, Store: h.store, Handle: nt.Handle, Log: log}
	h.s.Alert = nt
	poll := func() {
		t.Helper()
		if err := fd.Poll(ctx); err != nil {
			t.Fatal(err)
		}
	}
	vip := func(id, thread string) {
		h.gmail.Deliver(gmailtest.Message{ID: id, ThreadID: thread, LabelIDs: []string{"INBOX", "UNREAD"}, Headers: []gmail.Header{
			{Name: "From", Value: "Val Important <vip@example.com>"}, {Name: "Subject", Value: "Allotment rota"}}})
	}
	appSnoozes := func(thread string, at time.Time) {
		t.Helper()
		if err := gm.ModifyThread(ctx, thread, nil, []string{"INBOX"}); err != nil {
			t.Fatal(err)
		}
		h.snooze(thread, at)
	}
	alerts := func() []string {
		var out []string
		for _, p := range fakeAPNs.Accepted("alert") {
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
	h.gmail.FailNext(0, http.StatusBadRequest) // threads.get passes, the modify is refused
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
