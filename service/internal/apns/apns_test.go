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

func TestErrorKinds(t *testing.T) {
	f, c, _ := newFake(t)
	cases := []struct {
		reply          apnstest.Reply
		gone, refused  bool
		wantStatusText string
	}{
		{apnstest.Reply{Status: 410, Reason: "Unregistered"}, true, false, "410 Unregistered"},
		{apnstest.Reply{Status: 400, Reason: "BadDeviceToken"}, true, false, "400 BadDeviceToken"},
		{apnstest.Reply{Status: 400, Reason: "PayloadEmpty"}, false, true, "400 PayloadEmpty"},
		{apnstest.Reply{Status: 413, Reason: "PayloadTooLarge"}, false, true, "413 PayloadTooLarge"},
		{apnstest.Reply{Status: 400, Reason: "DeviceTokenNotForTopic"}, false, false, "400 DeviceTokenNotForTopic"},
		{apnstest.Reply{Status: 403, Reason: "InvalidProviderToken"}, false, false, "403 InvalidProviderToken"},
		{apnstest.Reply{Status: 429, Reason: "TooManyRequests"}, false, false, "429 TooManyRequests"},
		{apnstest.Reply{Status: 503, Reason: "ServiceUnavailable"}, false, false, "503 ServiceUnavailable"},
	}
	for _, tc := range cases {
		f.FailNext(tc.reply)
		err := c.Send(context.Background(), apns.Production, deviceA, apns.Sync(time.Now()))
		if err == nil || apns.DeviceGone(err) != tc.gone || apns.MessageRefused(err) != tc.refused {
			t.Errorf("%v: err = %v, gone %v, refused %v", tc.reply, err, apns.DeviceGone(err), apns.MessageRefused(err))
		}
		if err != nil && !strings.Contains(err.Error(), tc.wantStatusText) || strings.Contains(err.Error(), deviceA) {
			t.Errorf("%v: error text = %q", tc.reply, err)
		}
	}
}

func TestUnreachableIsPassingAndHidesTheToken(t *testing.T) {
	f, c, _ := newFake(t)
	f.Close()
	err := c.Send(context.Background(), apns.Production, deviceA, apns.Sync(time.Now()))
	if err == nil || apns.DeviceGone(err) || apns.MessageRefused(err) {
		t.Fatalf("err = %v, want a passing failure", err)
	}
	if strings.Contains(err.Error(), deviceA) {
		t.Errorf("error holds the device token: %v", err)
	}
}

func TestMalformedDeviceTokenNeverSent(t *testing.T) {
	f, c, _ := newFake(t)
	for _, d := range []string{"", "../../x", strings.ToUpper(deviceA), deviceA[:62], deviceA + "a"} {
		if err := c.Send(context.Background(), apns.Production, d, apns.Sync(time.Now())); !apns.DeviceGone(err) {
			t.Errorf("%q: err = %v, want DeviceGone", d, err)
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
	if !errors.As(err, &e) || e.Status != http.StatusForbidden || apns.MessageRefused(err) || apns.DeviceGone(err) {
		t.Errorf("err = %v, want a 403 that is neither the message's nor the device's", err)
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
}

func sortedKeys(m map[string]any) []string {
	var keys []string
	for k := range m {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	return keys
}
