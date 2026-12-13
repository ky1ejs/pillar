package apns_test

import (
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/apns/apnstest"
)

var (
	deviceA = strings.Repeat("ab", 32)
	deviceB = strings.Repeat("cd", 32)
)

func newFake(t *testing.T) (*apnstest.Server, *apns.Client, *ecdsa.PrivateKey) {
	t.Helper()
	key, _ := apnstest.Key(t)
	f := apnstest.New(t, &key.PublicKey)
	return f, f.Client(apns.NewSigner(key, apnstest.KeyID, apnstest.TeamID), apns.DefaultTopic), key
}

// TestAlertPayloadHoldsOnlyAnID is FR-5 and NFR-5: the payload APNs receives
// has exactly the allowed keys, and none of them carries mail.
func TestAlertPayloadHoldsOnlyAnID(t *testing.T) {
	f, c, _ := newFake(t)
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	for _, ts := range []bool{true, false} {
		if err := c.Send(context.Background(), apns.Production, deviceA, apns.Alert("18c0ffee", ts, now)); err != nil {
			t.Fatal(err)
		}
	}
	got := f.Accepted("alert")
	if len(got) != 2 {
		t.Fatalf("accepted %d alerts, want 2", len(got))
	}
	for i, want := range []string{"time-sensitive", "active"} {
		p := got[i]
		var payload map[string]any
		if err := json.Unmarshal(p.Payload, &payload); err != nil {
			t.Fatal(err)
		}
		if keys := sortedKeys(payload); !slices.Equal(keys, []string{"aps", "message_id"}) {
			t.Errorf("payload keys = %v, want aps and message_id only", keys)
		}
		aps, _ := payload["aps"].(map[string]any)
		if keys := sortedKeys(aps); !slices.Equal(keys, []string{"alert", "interruption-level", "mutable-content"}) {
			t.Errorf("aps keys = %v", keys)
		}
		alert, _ := aps["alert"].(map[string]any)
		if len(alert) != 1 || alert["title"] != apns.AlertTitle {
			t.Errorf("alert = %v, want the placeholder title only", alert)
		}
		if payload["message_id"] != "18c0ffee" || aps["interruption-level"] != want || aps["mutable-content"] != 1.0 {
			t.Errorf("payload = %s", p.Payload)
		}
		for _, banned := range []string{"from", "sender", "subject", "snippet", "body", "@"} {
			if strings.Contains(strings.ToLower(string(p.Payload)), banned) {
				t.Errorf("payload holds %q: %s", banned, p.Payload)
			}
		}
		h := p.Header
		if h.Get("apns-push-type") != "alert" || h.Get("apns-priority") != "10" || h.Get("apns-topic") != apns.DefaultTopic ||
			h.Get("apns-collapse-id") != "18c0ffee" || h.Get("apns-expiration") != strconv.FormatInt(now.Add(24*time.Hour).Unix(), 10) {
			t.Errorf("headers = %v", h)
		}
		if p.Proto != 2 {
			t.Errorf("sent over HTTP/%d, want 2", p.Proto)
		}
	}
}

func TestSyncPushIsSilentAndEmpty(t *testing.T) {
	f, c, _ := newFake(t)
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	if err := c.Send(context.Background(), apns.Sandbox, deviceA, apns.Sync(now)); err != nil {
		t.Fatal(err)
	}
	p := f.Accepted("background")
	if len(p) != 1 {
		t.Fatalf("accepted %d background pushes, want 1", len(p))
	}
	if string(p[0].Payload) != `{"aps":{"content-available":1}}` {
		t.Errorf("payload = %s", p[0].Payload)
	}
	h := p[0].Header
	if h.Get("apns-priority") != "5" || h.Get("apns-collapse-id") != "" || h.Get("apns-expiration") != strconv.FormatInt(now.Add(time.Hour).Unix(), 10) {
		t.Errorf("headers = %v", h)
	}
}

func TestEnvironmentPicksTheHost(t *testing.T) {
	key, _ := apnstest.Key(t)
	sandbox, production := apnstest.New(t, &key.PublicKey), apnstest.New(t, &key.PublicKey)
	c := apns.New(sandbox.Server.Client(), apns.NewSigner(key, apnstest.KeyID, apnstest.TeamID), apns.DefaultTopic)
	// Both fakes share httptest's certificate, so one client trusts both.
	c.Hosts = map[apns.Env]string{apns.Sandbox: sandbox.Listener.Addr().String(), apns.Production: production.Listener.Addr().String()}
	ctx := context.Background()
	c.Send(ctx, apns.Sandbox, deviceA, apns.Sync(time.Now()))
	c.Send(ctx, apns.Production, deviceB, apns.Sync(time.Now()))
	if s, p := sandbox.Accepted(""), production.Accepted(""); len(s) != 1 || s[0].Device != deviceA || len(p) != 1 || p[0].Device != deviceB {
		t.Errorf("sandbox got %v, production got %v", s, p)
	}
	if err := c.Send(ctx, "staging", deviceA, apns.Sync(time.Now())); err == nil {
		t.Error("an unknown environment was sent to")
	}
}

func TestErrorClasses(t *testing.T) {
	f, c, _ := newFake(t)
	cases := []struct {
		reply apnstest.Reply
		want  apns.Class
	}{
		{apnstest.Reply{Status: 410, Reason: "Unregistered"}, apns.Device},
		{apnstest.Reply{Status: 400, Reason: "BadDeviceToken"}, apns.Device},
		{apnstest.Reply{Status: 400, Reason: "DeviceTokenNotForTopic"}, apns.Device},
		{apnstest.Reply{Status: 410, Reason: "SomethingNew"}, apns.Device},
		{apnstest.Reply{Status: 403, Reason: "InvalidProviderToken"}, apns.Service},
		{apnstest.Reply{Status: 400, Reason: "BadTopic"}, apns.Service},
		{apnstest.Reply{Status: 403, Reason: "SomethingNew"}, apns.Service},
		{apnstest.Reply{Status: 400, Reason: "PayloadEmpty"}, apns.Message},
		{apnstest.Reply{Status: 413, Reason: "PayloadTooLarge"}, apns.Message},
		{apnstest.Reply{Status: 400, Reason: "BadCollapseId"}, apns.Message},
		{apnstest.Reply{Status: 400, Reason: "IdleTimeout"}, apns.Passing},
		{apnstest.Reply{Status: 429, Reason: "TooManyRequests"}, apns.Passing},
		{apnstest.Reply{Status: 503, Reason: "ServiceUnavailable"}, apns.Passing},
		{apnstest.Reply{Status: 502, Reason: ""}, apns.Passing},
		{apnstest.Reply{Status: 400, Reason: "SomethingNew"}, apns.Unknown},
	}
	for _, tc := range cases {
		f.FailNext(tc.reply)
		err := c.Send(context.Background(), apns.Production, deviceA, apns.Sync(time.Now()))
		if got := apns.Classify(err); err == nil || got != tc.want {
			t.Errorf("%v: err = %v, class %d, want %d", tc.reply, err, got, tc.want)
		}
		if err != nil && !strings.Contains(err.Error(), strconv.Itoa(tc.reply.Status)) || strings.Contains(err.Error(), deviceA) {
			t.Errorf("%v: error text = %q", tc.reply, err)
		}
	}
}

func TestUnreachableIsPassingAndHidesTheToken(t *testing.T) {
	f, c, _ := newFake(t)
	f.Close()
	err := c.Send(context.Background(), apns.Production, deviceA, apns.Sync(time.Now()))
	if err == nil || apns.Classify(err) != apns.Passing {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	if strings.Contains(err.Error(), deviceA) {
		t.Errorf("error holds the device token: %v", err)
	}
}

func TestMalformedDeviceTokenNeverSent(t *testing.T) {
	f, c, _ := newFake(t)
	for _, d := range []string{"", "../../x", strings.ToUpper(deviceA), deviceA[:62], deviceA + "a"} {
		if err := c.Send(context.Background(), apns.Production, d, apns.Sync(time.Now())); apns.Classify(err) != apns.Device {
			t.Errorf("%q: err = %v, want a Device error", d, err)
		}
	}
	if n := len(f.Requests()); n != 0 {
		t.Errorf("%d requests reached APNs", n)
	}
}

func TestWrongKeyIsRefused(t *testing.T) {
	key, _ := apnstest.Key(t)
	other, _ := apnstest.Key(t)
	f := apnstest.New(t, &key.PublicKey)
	c := f.Client(apns.NewSigner(other, apnstest.KeyID, apnstest.TeamID), apns.DefaultTopic)
	err := c.Send(context.Background(), apns.Production, deviceA, apns.Sync(time.Now()))
	var e *apns.Error
	if !errors.As(err, &e) || e.Status != http.StatusForbidden || apns.Classify(err) != apns.Service {
		t.Errorf("err = %v, want a 403 about the service", err)
	}
}

func TestLoadKey(t *testing.T) {
	dir := t.TempDir()
	_, p8 := apnstest.Key(t)
	good := filepath.Join(dir, "AuthKey.p8")
	os.WriteFile(good, p8, 0o600)
	if _, err := apns.LoadKey(good); err != nil {
		t.Errorf("good key: %v", err)
	}
	bad := filepath.Join(dir, "bad.p8")
	os.WriteFile(bad, []byte("-----BEGIN PRIVATE KEY-----\nbm90IGEga2V5\n-----END PRIVATE KEY-----\n"), 0o600)
	for _, p := range []string{bad, filepath.Join(dir, "missing.p8")} {
		if _, err := apns.LoadKey(p); err == nil {
			t.Errorf("%s: loaded", p)
		}
	}
	// A key passed where its path belongs never reaches the error.
	if _, err := apns.LoadKey(string(p8)); err == nil || strings.Contains(err.Error(), "PRIVATE KEY") || strings.Contains(err.Error(), dir) {
		t.Errorf("key as path: err = %v", err)
	}
	if _, err := apns.LoadKey(filepath.Join(dir, "missing.p8")); err == nil || strings.Contains(err.Error(), dir) {
		t.Errorf("missing file: err = %v, want no path", err)
	}
}

func sortedKeys(m map[string]any) []string {
	var keys []string
	for k := range m {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	return keys
}
