package notify

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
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
	"github.com/ky1ejs/pillar/service/internal/rules"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Made-up devices and people.
var (
	phone = store.Device{ID: "phone", Token: strings.Repeat("ab", 32), Env: "production"}
	pad   = store.Device{ID: "pad", Token: strings.Repeat("cd", 32), Env: "sandbox"}
)

const (
	vipAddr      = "vip@example.com"
	strangerAddr = "deals@shop.example.com"
)

type harness struct {
	t      *testing.T
	apns   *apnstest.Server
	store  *store.Store
	logs   *bytes.Buffer
	n      *Notifier
	now    time.Time
	signer *apns.Signer
	gmail  *gmailtest.Server
}

func newHarness(t *testing.T, devices ...store.Device) *harness {
	t.Helper()
	ctx := context.Background()
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "vip.md"), []byte("- "+vipAddr+"\n"), 0o600)
	st, err := store.Open(ctx, filepath.Join(dir, "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	key, _ := apnstest.Key(t)
	fake := apnstest.New(t, &key.PublicKey)
	h := &harness{t: t, apns: fake, store: st, logs: &bytes.Buffer{}, now: time.Now().UTC().Truncate(time.Second),
		signer: apns.NewSigner(key, apnstest.KeyID, apnstest.TeamID)}
	log := slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	g := gmailtest.New(t)
	h.gmail = g
	h.n = &Notifier{
		Rules: &rules.Rules{Gmail: g.GmailClient(), Store: st, VIP: rules.NewVIPList(filepath.Join(dir, "vip.md"), log), Log: log},
		Store: st,
		APNs:  fake.Client(h.signer, apns.DefaultTopic),
		Log:   log,
		now:   func() time.Time { return h.now },
	}
	for _, d := range devices {
		if err := st.PutDevice(ctx, d, h.now); err != nil {
			t.Fatal(err)
		}
	}
	return h
}

// setFeedPassed records a poll that began at t and has finished: the feed's
// BeginFeedPass then FinishFeedPass, in one call.
func setFeedPassed(ctx context.Context, s *store.Store, t time.Time) error {
	p, err := s.BeginFeedPass(ctx, t)
	if err != nil {
		return err
	}
	return s.FinishFeedPass(ctx, p)
}

func mail(id, from string, labels ...string) gmail.Message {
	return gmail.Message{ID: id, ThreadID: id, LabelIDs: append([]string{"INBOX"}, labels...), Headers: []gmail.Header{
		{Name: "From", Value: "Sam Sender <" + from + ">"},
		{Name: "Subject", Value: "Plum harvest plans"},
	}}
}

// alerts returns the message ids and interruption levels of the alerts APNs
// took, per device.
func (h *harness) alerts() map[string][]string {
	out := map[string][]string{}
	for _, p := range h.apns.Accepted("alert") {
		var payload struct {
			APS struct {
				Level string `json:"interruption-level"`
			} `json:"aps"`
			MessageID string `json:"message_id"`
		}
		json.Unmarshal(p.Payload, &payload)
		out[p.Device] = append(out[p.Device], payload.MessageID+":"+payload.APS.Level)
	}
	return out
}

func (h *harness) syncs(device string) int {
	n := 0
	for _, p := range h.apns.Accepted("background") {
		if p.Device == device {
			n++
		}
	}
	return n
}

func (h *harness) notified() []string {
	h.t.Helper()
	list, err := h.store.NotifiedSince(context.Background(), h.now.Add(-retention))
	if err != nil {
		h.t.Fatal(err)
	}
	var out []string
	for _, n := range list {
		out = append(out, n.MessageID+":"+n.Level+":"+n.Reason)
	}
	return out
}

func TestVIPAlertsEveryDeviceAndIsRecorded(t *testing.T) {
	h := newHarness(t, phone, pad)
	ctx := context.Background()
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if err := h.n.Handle(ctx, mail("m2", strangerAddr, "CATEGORY_PROMOTIONS")); err != nil {
		t.Fatal(err)
	}
	want := map[string][]string{phone.Token: {"m1:time-sensitive"}, pad.Token: {"m1:time-sensitive"}}
	if got := h.alerts(); len(got) != 2 || !slices.Equal(got[phone.Token], want[phone.Token]) || !slices.Equal(got[pad.Token], want[pad.Token]) {
		t.Errorf("alerts = %v, want %v", got, want)
	}
	// FR-33: every new inbox message syncs, alerting or not.
	if h.syncs(phone.Token) != 2 || h.syncs(pad.Token) != 2 {
		t.Errorf("syncs = %d and %d, want 2 each", h.syncs(phone.Token), h.syncs(pad.Token))
	}
	// FR-9: the notified list is what APNs took, once per message.
	if got := h.notified(); !slices.Equal(got, []string{"m1:time_sensitive:vip"}) {
		t.Errorf("notified = %v", got)
	}
}

// TestOneDeviceFailingNeitherBlocksNorRepeats: a passing failure on one device
// backs off and doesn't count; the retry sends to that device alone.
func TestOneDeviceFailingNeitherBlocksNorRepeats(t *testing.T) {
	h := newHarness(t, phone, pad)
	ctx := context.Background()
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusServiceUnavailable, Reason: "ServiceUnavailable"},
		apnstest.Reply{Status: http.StatusTooManyRequests, Reason: "TooManyRequests"})
	err := h.n.Handle(ctx, mail("m1", vipAddr))
	if !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	if got := h.alerts(); len(got[phone.Token]) != 1 || len(got[pad.Token]) != 0 {
		t.Errorf("after the failure: alerts = %v", got)
	}
	// The alert reached the phone, so it is recorded already.
	if got := h.notified(); len(got) != 1 {
		t.Errorf("notified = %v", got)
	}
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatalf("retry: %v", err)
	}
	if got := h.alerts(); len(got[phone.Token]) != 1 || len(got[pad.Token]) != 1 {
		t.Errorf("after the retry: alerts = %v, want one each", got)
	}
	if h.syncs(phone.Token) != 1 || h.syncs(pad.Token) != 1 {
		t.Errorf("syncs = %d and %d, want 1 each", h.syncs(phone.Token), h.syncs(pad.Token))
	}
	if got := h.notified(); len(got) != 1 {
		t.Errorf("notified = %v, want one record", got)
	}
}

// TestRetriedMessageKeepsItsClaimsPastRetention is the task's probe: the pad
// fails in passing, so the feed retries m1 and finishes no poll meanwhile;
// the clock moves past the retention, another message prunes, and the retry
// of m1 must not alert the phone again. Once the feed has finished a poll
// begun after m1's claims, they go with the next prune past the retention.
func TestRetriedMessageKeepsItsClaimsPastRetention(t *testing.T) {
	h := newHarness(t, phone, pad)
	ctx := context.Background()
	// The feed's last finished poll began before m1 arrived.
	if err := setFeedPassed(ctx, h.store, h.now.Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusServiceUnavailable, Reason: "ServiceUnavailable"})
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	h.now = h.now.Add(retention + 24*time.Hour)
	if err := h.n.Handle(ctx, mail("m2", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatalf("retry: %v", err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive", "m2:time-sensitive"}) {
		t.Errorf("phone alerts = %v, want m1 once and m2 once", got)
	}
	if got := h.alerts()[pad.Token]; !slices.Equal(got, []string{"m2:time-sensitive", "m1:time-sensitive"}) {
		t.Errorf("pad alerts = %v, want m2, then m1 on the retry", got)
	}
	// The feed finishes a poll begun now; past the retention, m1's claims go.
	if err := setFeedPassed(ctx, h.store, h.now.Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(retention + time.Hour)
	if err := h.n.Handle(ctx, mail("m3", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if ok, _, _ := h.store.ClaimDelivery(ctx, "m1", phone.ID, "alert", h.now); !ok {
		t.Error("m1's claims survived the feed passing it over a week ago")
	}
}

func TestDeadTokenIsDroppedAndOthersStillAlert(t *testing.T) {
	h := newHarness(t, phone, pad)
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusGone, Reason: "Unregistered"})
	if err := h.n.Handle(context.Background(), mail("m1", vipAddr)); err != nil {
		t.Fatalf("a dead token failed the message: %v", err)
	}
	devices, _ := h.store.Devices(context.Background())
	if len(devices) != 1 || devices[0].ID != phone.ID {
		t.Errorf("devices = %v, want the phone only", devices)
	}
	if got := h.alerts(); len(got[phone.Token]) != 1 || h.syncs(phone.Token) != 1 {
		t.Errorf("the phone got alerts %v and %d syncs", got, h.syncs(phone.Token))
	}
}

func TestRefusedPayloadIsAboutTheMessage(t *testing.T) {
	h := newHarness(t, phone)
	h.apns.FailNext(apnstest.Reply{Status: http.StatusBadRequest, Reason: "PayloadTooLarge"})
	err := h.n.Handle(context.Background(), mail("m1", vipAddr))
	if err == nil || feed.IsTransient(err) {
		t.Fatalf("err = %v, want an error that counts toward the feed's limit", err)
	}
	if got := h.notified(); len(got) != 0 {
		t.Errorf("notified = %v, want none: nothing alerted", got)
	}
	// The sync still went, and the retry sends the alert.
	if err := h.n.Handle(context.Background(), mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if len(h.alerts()[phone.Token]) != 1 || h.syncs(phone.Token) != 1 {
		t.Errorf("alerts %v, syncs %d", h.alerts(), h.syncs(phone.Token))
	}
}

func TestUnreachableAPNsBacksOff(t *testing.T) {
	h := newHarness(t, phone)
	h.apns.Close()
	err := h.n.Handle(context.Background(), mail("m1", vipAddr))
	if !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	if got := h.notified(); len(got) != 0 {
		t.Errorf("notified = %v", got)
	}
	// A refused dial never reached APNs, so the claim is released for the
	// retry.
	if ok, state, _ := h.store.ClaimDelivery(context.Background(), "m1", phone.ID, kindAlert, h.now); !ok {
		t.Errorf("the claim after a dial failure is %q, want released", state)
	}
}

func TestPushesOffSendsNothing(t *testing.T) {
	h := newHarness(t, phone)
	h.n.APNs = nil
	if err := h.n.Handle(context.Background(), mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if n := len(h.apns.Requests()); n != 0 || len(h.notified()) != 0 {
		t.Errorf("pushes off sent %d and recorded %v", n, h.notified())
	}
	if !strings.Contains(h.logs.String(), `"notify":"time_sensitive"`) {
		t.Errorf("the decision was not logged:\n%s", h.logs)
	}
}

func TestNormalLevelIsActive(t *testing.T) {
	h := newHarness(t, phone)
	if err := h.n.Alert(context.Background(), "m9", rules.Decision{Level: rules.Normal, Reason: rules.ReasonWroteTo}); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m9:active"}) {
		t.Errorf("alerts = %v", got)
	}
	if err := h.n.Alert(context.Background(), "m10", rules.Decision{Level: rules.Silent, Reason: rules.ReasonNoRule}); err != nil || len(h.apns.Accepted("alert")) != 1 {
		t.Errorf("a silent decision alerted: %v", err)
	}
}

func TestLogsHoldNoTokenOrMail(t *testing.T) {
	h := newHarness(t, phone, pad)
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusGone, Reason: "Unregistered"})
	h.apns.FailDevice(phone.Token, apnstest.Reply{Status: http.StatusServiceUnavailable})
	h.n.Handle(context.Background(), mail("m1", vipAddr))
	out := h.logs.String()
	for _, s := range []string{phone.Token, pad.Token, vipAddr, "Plum", "Sam Sender", "bearer"} {
		if strings.Contains(out, s) {
			t.Errorf("logs hold %q:\n%s", s, out)
		}
	}
	if !strings.Contains(out, apns.TokenHash(pad.Token)) {
		t.Errorf("logs do not name the dropped device by its hash:\n%s", out)
	}
}

// TestTokenForAnotherAppIsDropped is the review's probe: a device answering
// DeviceTokenNotForTopic every time must not stall the message.
func TestTokenForAnotherAppIsDropped(t *testing.T) {
	h := newHarness(t, phone, pad)
	bad := apnstest.Reply{Status: http.StatusBadRequest, Reason: "DeviceTokenNotForTopic"}
	h.apns.FailDevice(pad.Token, bad, bad, bad)
	if err := h.n.Handle(context.Background(), mail("m1", vipAddr)); err != nil {
		t.Fatalf("a token for another app failed the message: %v", err)
	}
	devices, _ := h.store.Devices(context.Background())
	if len(devices) != 1 || devices[0].ID != phone.ID {
		t.Errorf("devices = %v, want the phone only", devices)
	}
	if got := h.alerts(); len(got[phone.Token]) != 1 || len(h.notified()) != 1 {
		t.Errorf("alerts = %v, notified = %v", got, h.notified())
	}
}

// TestErrorClassesAndTheFeed checks one reason from each class against the
// feed's contract: whether it counts, and whether the device stays.
func TestErrorClassesAndTheFeed(t *testing.T) {
	cases := []struct {
		reply       apnstest.Reply
		counts      bool
		backoff     bool
		deviceStays bool
		level       string
	}{
		{apnstest.Reply{Status: 403, Reason: "InvalidProviderToken"}, false, true, true, "ERROR"},
		{apnstest.Reply{Status: 400, Reason: "BadTopic"}, false, true, true, "ERROR"},
		{apnstest.Reply{Status: 400, Reason: "IdleTimeout"}, false, true, true, "WARN"},
		{apnstest.Reply{Status: 400, Reason: "BadCollapseId"}, true, false, true, "ERROR"},
		{apnstest.Reply{Status: 400, Reason: "SomethingNew"}, false, false, true, "ERROR"},
		{apnstest.Reply{Status: 410, Reason: "ExpiredToken"}, false, false, false, "INFO"},
	}
	for _, c := range cases {
		h := newHarness(t, phone)
		h.apns.FailNext(c.reply)
		err := h.n.Handle(context.Background(), mail("m1", vipAddr))
		if counts := err != nil && !feed.IsTransient(err); counts != c.counts {
			t.Errorf("%v: err = %v, counts %v, want %v", c.reply, err, counts, c.counts)
		}
		if backoff := err != nil && feed.IsTransient(err); backoff != c.backoff {
			t.Errorf("%v: err = %v, backs off %v, want %v", c.reply, err, backoff, c.backoff)
		}
		devices, _ := h.store.Devices(context.Background())
		if stays := len(devices) == 1; stays != c.deviceStays {
			t.Errorf("%v: device stays %v, want %v", c.reply, stays, c.deviceStays)
		}
		if !strings.Contains(h.logs.String(), `"level":"`+c.level+`"`) || !strings.Contains(h.logs.String(), c.reply.Reason) {
			t.Errorf("%v: no %s log naming the reason:\n%s", c.reply, c.level, h.logs)
		}
	}
}

// TestRestartLeavesAStaleClaimUnconfirmed: a claim a crash left unsent is not
// sent again and is not listed as notified.
func TestRestartLeavesAStaleClaimUnconfirmed(t *testing.T) {
	h := newHarness(t, phone, pad)
	ctx := context.Background()
	h.store.ClaimDelivery(ctx, "m2", phone.ID, kindAlert, h.now) // the crash's leftover
	if err := h.n.Recover(ctx); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(h.logs.String(), "unconfirmed") || !strings.Contains(h.logs.String(), "m2") {
		t.Errorf("the stale claim was not logged:\n%s", h.logs)
	}
	if err := h.n.Handle(ctx, mail("m2", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts(); len(got[phone.Token]) != 0 || len(got[pad.Token]) != 1 {
		t.Errorf("alerts = %v, want the pad only", got)
	}
	// The pad's alert is sent, so the message is listed; the phone's isn't.
	if got := h.notified(); len(got) != 1 {
		t.Errorf("notified = %v", got)
	}

	// With only the stale device, nothing is listed.
	h2 := newHarness(t, phone)
	h2.store.ClaimDelivery(ctx, "m3", phone.ID, kindAlert, h2.now)
	h2.n.Recover(ctx)
	if err := h2.n.Handle(ctx, mail("m3", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if len(h2.apns.Accepted("alert")) != 0 || len(h2.notified()) != 0 {
		t.Errorf("a stale claim was sent or listed: alerts %v, notified %v", h2.alerts(), h2.notified())
	}
}

// clientWith points the notifier at the fake through a client whose
// transport is wrapped, with a timeout.
func (h *harness) clientWith(wrap func(http.RoundTripper) http.RoundTripper, timeout time.Duration) {
	base := h.apns.Server.Client().Transport
	c := apns.New(&http.Client{Transport: wrap(base), Timeout: timeout}, h.signer, apns.DefaultTopic)
	host := h.apns.Listener.Addr().String()
	c.Hosts = map[apns.Env]string{apns.Sandbox: host, apns.Production: host}
	h.n.APNs = c
}

// loseAnswer passes each request to APNs and then drops the answer, as a
// connection lost after the write would.
type loseAnswer struct{ base http.RoundTripper }

func (l loseAnswer) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := l.base.RoundTrip(r)
	if err == nil {
		resp.Body.Close()
	}
	return nil, errors.New("net/http: timeout awaiting response headers")
}

func (h *harness) state(messageID, deviceID, kind string) string {
	h.t.Helper()
	ok, state, err := h.store.ClaimDelivery(context.Background(), messageID, deviceID, kind, h.now)
	if err != nil || ok {
		h.t.Fatalf("no claim for %s on %s (%v)", messageID, deviceID, err)
	}
	return state
}

// TestLostAnswerIsNeverResent is the review's probe: APNs took the alert and
// the answer was lost. The push is unconfirmed, the retry sends nothing, and
// the device got one alert.
func TestLostAnswerIsNeverResent(t *testing.T) {
	h := newHarness(t, phone)
	h.clientWith(func(b http.RoundTripper) http.RoundTripper { return loseAnswer{b} }, 0)
	ctx := context.Background()
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	if got := h.state("m1", phone.ID, kindAlert); got != store.Unconfirmed {
		t.Errorf("alert state = %q, want unconfirmed", got)
	}
	h.n.APNs = h.apns.Client(h.signer, apns.DefaultTopic) // the network is back
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatalf("retry: %v", err)
	}
	if got := h.alerts()[phone.Token]; len(got) != 1 {
		t.Errorf("the phone got alerts %v, want exactly one", got)
	}
	if h.syncs(phone.Token) != 1 {
		t.Errorf("the phone got %d syncs, want one", h.syncs(phone.Token))
	}
	if got := h.notified(); len(got) != 0 {
		t.Errorf("notified = %v, want nothing: no send was confirmed", got)
	}
	if n := strings.Count(h.logs.String(), "unconfirmed and won't be sent again"); n != 2 {
		t.Errorf("logged %d unconfirmed pushes, want 2 (alert and sync), once each:\n%s", n, h.logs)
	}
}

// TestTimeoutIsUnconfirmed: APNs never answers in time. Unconfirmed, and the
// retry doesn't send it again.
func TestTimeoutIsUnconfirmed(t *testing.T) {
	h := newHarness(t, phone)
	h.clientWith(func(b http.RoundTripper) http.RoundTripper { return b }, 200*time.Millisecond)
	h.apns.FailNext(apnstest.Reply{Delay: 2 * time.Second}, apnstest.Reply{Delay: 2 * time.Second})
	ctx := context.Background()
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	if got := h.state("m1", phone.ID, kindAlert); got != store.Unconfirmed {
		t.Errorf("alert state = %q, want unconfirmed", got)
	}
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if n := len(h.apns.Requests()); n != 2 {
		t.Errorf("APNs got %d requests, want the first alert and sync only", n)
	}
}

// TestCancelledBeforeSendingIsReleased: a context cancelled before the
// request is written never reached APNs.
func TestCancelledBeforeSendingIsReleased(t *testing.T) {
	h := newHarness(t, phone)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err := h.n.fanout(ctx, "m1", kindAlert, apns.Alert("m1", true, h.now))
	if err == nil || apns.MaybeDelivered(err) {
		t.Fatalf("err = %v, want a failure before sending", err)
	}
	if ok, state, _ := h.store.ClaimDelivery(context.Background(), "m1", phone.ID, kindAlert, h.now); !ok {
		t.Errorf("claim is %q, want released", state)
	}
	if n := len(h.apns.Requests()); n != 0 {
		t.Errorf("APNs got %d requests", n)
	}
}

// TestUnknownReasonIsTheDevicesFailure: a device that keeps answering a
// reason the service doesn't know fails only its own pushes, never the
// message, and is disabled after a run of them; a success ends the run.
func TestUnknownReasonIsTheDevicesFailure(t *testing.T) {
	h := newHarness(t, phone, pad)
	h.n.MaxUnknownFailures = 3
	odd := apnstest.Reply{Status: http.StatusBadRequest, Reason: "SomeNewReason"}
	ctx := context.Background()
	// Two refusals (alert and sync of m1), then a success ends the run.
	h.apns.FailDevice(phone.Token, odd, odd)
	for _, id := range []string{"m1", "m2"} {
		if err := h.n.Handle(ctx, mail(id, vipAddr)); err != nil {
			t.Fatalf("%s: %v", id, err)
		}
	}
	if got := h.state("m1", phone.ID, kindAlert); got != store.Failed {
		t.Errorf("m1 alert state = %q, want failed", got)
	}
	// Now three in a row: the phone is disabled; the pad never misses.
	h.apns.FailDevice(phone.Token, odd, odd, odd, odd)
	for _, id := range []string{"m3", "m4"} {
		if err := h.n.Handle(ctx, mail(id, vipAddr)); err != nil {
			t.Fatalf("%s: %v", id, err)
		}
	}
	devices, _ := h.store.Devices(ctx)
	if len(devices) != 1 || devices[0].ID != pad.ID {
		t.Errorf("devices = %v, want the phone disabled", devices)
	}
	if got := h.alerts(); len(got[pad.Token]) != 4 || len(got[phone.Token]) != 1 {
		t.Errorf("alerts = %v, want 4 on the pad and m2's on the phone", got)
	}
	if !strings.Contains(h.logs.String(), "SomeNewReason") || !strings.Contains(h.logs.String(), "disabled a device") {
		t.Errorf("logs don't name the reason or the disabling:\n%s", h.logs)
	}
	// Registering again enables it.
	h.store.PutDevice(ctx, phone, h.now)
	if devices, _ := h.store.Devices(ctx); len(devices) != 2 {
		t.Errorf("re-registering didn't enable the phone: %v", devices)
	}
}

// A snooze's return alerts at the normal level, even for a message that
// alerted when it arrived, once per return and device however often it is
// retried, and a later return of the same thread alerts again.
func TestSnoozeAlertIsOncePerReturn(t *testing.T) {
	h := newHarness(t, phone)
	ctx := context.Background()
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	first, second := h.now.Add(time.Hour), h.now.Add(2*time.Hour)
	for _, at := range []time.Time{first, first, second} {
		if err := h.n.SnoozeAlert(ctx, "m1", at, false); err != nil {
			t.Fatal(err)
		}
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive", "m1:active", "m1:active"}) {
		t.Errorf("alerts = %v, want the arrival's, then one per return", got)
	}
	if h.syncs(phone.Token) != 1 {
		t.Errorf("a return sent a sync push")
	}
	if got := h.notified(); !slices.Equal(got, []string{"m1:time_sensitive:vip"}) {
		t.Errorf("notified = %v, want the first alert's record kept", got)
	}

	h2 := newHarness(t, phone)
	h2.n.SnoozeAlert(ctx, "m2", first, true)
	if got := h2.notified(); !slices.Equal(got, []string{"m2:normal:snooze"}) {
		t.Errorf("notified = %v", got)
	}
	h2.n.APNs = nil
	if err := h2.n.SnoozeAlert(ctx, "m3", first, true); err != nil || len(h2.alerts()[phone.Token]) != 1 {
		t.Errorf("pushes off: err %v, alerts %v", err, h2.alerts())
	}
}

// A feed alert older than the retention, whose feed record is gone, never
// silences a return that takes the arrival over, even with no mail handled
// since to prune it.
func TestStaleArrivalClaimDoesNotSilenceAReturn(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, phone)
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	// The feed goes on finishing polls, with no new mail.
	if err := setFeedPassed(ctx, h.store, h.now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(retention + 24*time.Hour)
	if err := h.n.SnoozeAlert(ctx, "m1", h.now, true); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive", "m1:active"}) {
		t.Errorf("alerts = %v, want the arrival's, then the return's", got)
	}
}

// The feed alerted the phone for m1, a passing failure on the pad kept it
// retrying, and m1 left the inbox (a snooze) before the retry, so the feed
// dropped it with no record and went on. Two weeks later the return takes
// m1's arrival over, as for a message the feed never handled, and every
// device gets it.
func TestStaleClaimOfADroppedMessageDoesNotSilenceAReturn(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, phone, pad)
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusServiceUnavailable, Reason: "ServiceUnavailable"})
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	// The retry finds m1 out of the inbox, drops it, and the poll finishes.
	if err := setFeedPassed(ctx, h.store, h.now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(2 * retention)
	if _, err := h.store.PutSnooze(ctx, "m1", h.now, h.now); err != nil {
		t.Fatal(err)
	}
	z, _, err := h.store.GetSnooze(ctx, "m1")
	if err != nil {
		t.Fatal(err)
	}
	held, arrival, err := h.store.ChooseReturn(ctx, z, []string{"m1"}, "m1", h.now)
	if err != nil || !held || !arrival {
		t.Fatalf("ChooseReturn = %v, %v, %v; want held, the arrival", held, arrival, err)
	}
	if err := h.n.SnoozeAlert(ctx, "m1", h.now, arrival); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive", "m1:active"}) {
		t.Errorf("phone alerts = %v, want the feed's, then the return's", got)
	}
	if got := h.alerts()[pad.Token]; !slices.Equal(got, []string{"m1:active"}) {
		t.Errorf("pad alerts = %v, want the return's", got)
	}
}

// A return whose alert fails in passing on one device is retried past the
// retention, with the feed finishing polls meanwhile: the device that took
// the return's alert never gets it twice. Once the return is done, its
// claims go.
func TestReturnRetriedPastRetentionKeepsItsClaims(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, phone, pad)
	if _, err := h.store.PutSnooze(ctx, "t1", h.now, h.now); err != nil {
		t.Fatal(err)
	}
	z, _, _ := h.store.GetSnooze(ctx, "t1")
	if held, _, err := h.store.ChooseReturn(ctx, z, []string{"m1"}, "m1", h.now); err != nil || !held {
		t.Fatalf("ChooseReturn = %v, %v", held, err)
	}
	if moved, err := h.store.AdvanceSnooze(ctx, z, store.SnoozeReturned, "m1", h.now); err != nil || !moved {
		t.Fatalf("AdvanceSnooze = %v, %v", moved, err)
	}
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusServiceUnavailable, Reason: "ServiceUnavailable"})
	if err := h.n.SnoozeAlert(ctx, "m1", z.ReturnAt, true); !feed.IsTransient(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	h.now = h.now.Add(retention + 24*time.Hour)
	if err := setFeedPassed(ctx, h.store, h.now); err != nil {
		t.Fatal(err)
	}
	if err := h.n.SnoozeAlert(ctx, "m1", z.ReturnAt, true); err != nil {
		t.Fatalf("retry: %v", err)
	}
	for _, d := range []store.Device{phone, pad} {
		if got := h.alerts()[d.Token]; !slices.Equal(got, []string{"m1:active"}) {
			t.Errorf("%s alerts = %v, want the return's once", d.ID, got)
		}
	}
	z.State = store.SnoozeReturned
	if moved, err := h.store.AdvanceSnooze(ctx, z, store.SnoozeDone, "m1", h.now); err != nil || !moved {
		t.Fatalf("AdvanceSnooze = %v, %v", moved, err)
	}
	h.now = h.now.Add(retention + time.Hour)
	if err := setFeedPassed(ctx, h.store, h.now); err != nil {
		t.Fatal(err)
	}
	if err := h.store.PrunePushes(ctx, h.now.Add(-retention)); err != nil {
		t.Fatal(err)
	}
	if ok, _, _ := h.store.ClaimDelivery(ctx, "m1", phone.ID, "alert", h.now); !ok {
		t.Error("a done return's claims were kept")
	}
}

// A return that took a message's arrival over shares the arrival alert's
// claim with the feed's handler: whichever claims a device first sends, at its
// level, and the other sends nothing, in either order.
func TestArrivalAlertIsOnePerMessageWhoeverAsks(t *testing.T) {
	ctx := context.Background()
	at := time.Now().Add(time.Hour)

	h := newHarness(t, phone)
	h.n.SnoozeAlert(ctx, "m1", at, true)
	h.n.SnoozeAlert(ctx, "m1", at, true)
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:active"}) {
		t.Errorf("return first: alerts = %v, want the return's alone", got)
	}
	if h.syncs(phone.Token) != 1 {
		t.Error("the feed's sync push was dropped")
	}

	h2 := newHarness(t, phone)
	if err := h2.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	h2.n.SnoozeAlert(ctx, "m1", at, true)
	if got := h2.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive"}) {
		t.Errorf("feed first: alerts = %v, want the feed's alone", got)
	}
}

// The change feed, on the real clock, finishes a poll; the clock is then set
// back an hour, which the notifier's injected clock reads, so feed.passed_at
// is an hour ahead of every claim made since. The pad fails in passing, so
// the feed retries m1, finishing no poll, while 8 days pass and another
// message prunes. The phone, which took m1's alert, must get it once. Once
// the feed has finished m1, its claims go with the retention.
func TestRetriedMessageKeepsItsClaimsAfterAClockSetBack(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, phone, pad)
	f := &feed.Feed{Gmail: h.gmail.GmailClient(), Store: h.store, Handle: h.n.Handle, Log: h.n.Log}
	// The first poll starts at the current history id; the second is a whole
	// poll, with no mail.
	for range 2 {
		if err := f.Poll(ctx); err != nil {
			t.Fatal(err)
		}
	}
	h.now = time.Now().UTC().Truncate(time.Second).Add(-time.Hour)
	h.gmail.Deliver(gmailtest.Message{ID: "m1", ThreadID: "m1", LabelIDs: []string{"INBOX"}, Headers: mail("m1", vipAddr).Headers})
	h.apns.FailDevice(pad.Token, apnstest.Reply{Status: http.StatusServiceUnavailable, Reason: "ServiceUnavailable"})
	if err := f.Poll(ctx); !feed.IsTransient(err) {
		t.Fatalf("first try: %v, want a passing failure", err)
	}
	h.now = h.now.Add(retention + 24*time.Hour)
	if err := h.n.Handle(ctx, mail("m2", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if err := f.Poll(ctx); err != nil {
		t.Fatalf("retry: %v", err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive", "m2:time-sensitive"}) {
		t.Errorf("phone alerts = %v, want m1 once and m2 once", got)
	}
	if got := h.alerts()[pad.Token]; !slices.Equal(got, []string{"m2:time-sensitive", "m1:time-sensitive"}) {
		t.Errorf("pad alerts = %v, want m2, then m1 on the retry", got)
	}
	h.now = h.now.Add(retention)
	if err := h.n.Handle(ctx, mail("m3", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if ok, _, err := h.store.ClaimDelivery(ctx, "m1", phone.ID, "alert", h.now); err != nil || !ok {
		t.Errorf("m1's claims after the feed finished it: free = %v, %v; want pruned", ok, err)
	}
}

// A poll finishes while the clock runs an hour fast; the clock is set back
// and the feed alerts the phone for m1. Seven days and 30 minutes later by
// the clock, with polls finishing meanwhile, m1's feed record is gone and a
// snooze return brings m1 back as its arrival. The feed's alert is over 7
// days old and passed, so it does not silence the return.
func TestPassedAlertDoesNotSilenceAReturnAfterAClockSetBack(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, phone)
	if err := setFeedPassed(ctx, h.store, h.now.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	if err := h.store.MarkEmitted(ctx, "m1", h.now); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(retention + 30*time.Minute)
	if err := setFeedPassed(ctx, h.store, h.now.Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	if err := h.store.PruneEmitted(ctx, h.now.Add(-retention)); err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.PutSnooze(ctx, "m1", h.now, h.now.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	z, _, err := h.store.GetSnooze(ctx, "m1")
	if err != nil {
		t.Fatal(err)
	}
	held, arrival, err := h.store.ChooseReturn(ctx, z, []string{"m1"}, "m1", h.now)
	if err != nil || !held || !arrival {
		t.Fatalf("ChooseReturn = %v, %v, %v; want held, the arrival", held, arrival, err)
	}
	if err := h.n.SnoozeAlert(ctx, "m1", h.now, arrival); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive", "m1:active"}) {
		t.Errorf("alerts = %v, want the feed's, then the return's", got)
	}
}

// The clock runs an hour fast when the feed alerts the phone for m1, and is
// then set back. Seven days and 30 minutes after the step, by the clock, the
// claim reads as 6 days 23 hours 30 minutes old, so it is not yet over 7 days
// although the feed passed it long ago; a snooze return that takes m1's
// arrival over is silenced by it, for up to the size of the step; once the
// step has passed, the claim is over 7 days old and goes.
func TestClaimMadeBeforeAClockStepBackSilencesAReturnForTheStep(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, phone)
	step := time.Hour
	h.now = h.now.Add(step) // the fast clock
	if err := h.n.Handle(ctx, mail("m1", vipAddr)); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(-step + retention + 30*time.Minute) // set back, then 7 days 30 minutes on
	if err := setFeedPassed(ctx, h.store, h.now.Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	if _, err := h.store.PutSnooze(ctx, "m1", h.now, h.now.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	z, _, err := h.store.GetSnooze(ctx, "m1")
	if err != nil {
		t.Fatal(err)
	}
	held, arrival, err := h.store.ChooseReturn(ctx, z, []string{"m1"}, "m1", h.now)
	if err != nil || !held || !arrival {
		t.Fatalf("ChooseReturn = %v, %v, %v; want held, the arrival", held, arrival, err)
	}
	if err := h.n.SnoozeAlert(ctx, "m1", h.now, arrival); err != nil {
		t.Fatal(err)
	}
	if got := h.alerts()[phone.Token]; !slices.Equal(got, []string{"m1:time-sensitive"}) {
		t.Errorf("alerts = %v, want only the feed's: the claim made before the step silences the return", got)
	}
	// Once the clock has passed the step, the claim reads as over 7 days old
	// and the next prune takes it.
	h.now = h.now.Add(step)
	if err := setFeedPassed(ctx, h.store, h.now); err != nil {
		t.Fatal(err)
	}
	if err := h.store.PrunePushes(ctx, h.now.Add(-retention)); err != nil {
		t.Fatal(err)
	}
	if ok, _, _ := h.store.ClaimDelivery(ctx, "m1", phone.ID, "alert", h.now); !ok {
		t.Error("the claim was still kept a whole step after it should have gone")
	}
}
