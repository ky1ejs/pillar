package server

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/rules"
	"github.com/ky1ejs/pillar/service/internal/store"
)

var (
	testNow   = time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)
	testToken = strings.Repeat("0f", 32)
)

func newPushServer(t *testing.T) (http.Handler, *store.Store, *bytes.Buffer) {
	t.Helper()
	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	logs := &bytes.Buffer{}
	log := slog.New(slog.NewJSONHandler(logs, nil))
	h := New("dev", testNow, func() time.Time { return testNow }, WithPushes(st, &rules.Rules{Store: st, Log: log}, log))
	return h, st, logs
}

func do(h http.Handler, method, path, contentType, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func errorCode(rec *httptest.ResponseRecorder) string {
	var e AuthError
	json.Unmarshal(rec.Body.Bytes(), &e)
	return e.Error
}

func TestPushEndpointsNotConfigured(t *testing.T) {
	h := New("dev", testNow, time.Now)
	for _, r := range [][2]string{{"PUT", "/v1/devices/phone"}, {"DELETE", "/v1/devices/phone"}, {"POST", "/v1/mute"}, {"GET", "/v1/notified"}} {
		if rec := do(h, r[0], r[1], "application/json", `{}`); rec.Code != http.StatusServiceUnavailable {
			t.Errorf("%s %s = %d, want 503", r[0], r[1], rec.Code)
		}
	}
}

func TestRegisterAndRemoveDevice(t *testing.T) {
	h, st, logs := newPushServer(t)
	ctx := context.Background()
	rec := do(h, "PUT", "/v1/devices/3F2504E0-4F89-11D3-9A0C-0305E82C3301", "application/json",
		`{"token":"`+strings.ToUpper(testToken)+`","environment":"sandbox"}`)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("PUT = %d %s", rec.Code, rec.Body)
	}
	got, _ := st.Devices(ctx)
	if !slices.Equal(got, []store.Device{{ID: "3F2504E0-4F89-11D3-9A0C-0305E82C3301", Token: testToken, Env: "sandbox"}}) {
		t.Errorf("devices = %v", got)
	}
	if strings.Contains(strings.ToLower(logs.String()), testToken) {
		t.Errorf("logs hold the token:\n%s", logs)
	}
	if rec := do(h, "DELETE", "/v1/devices/3F2504E0-4F89-11D3-9A0C-0305E82C3301", "", ""); rec.Code != http.StatusNoContent {
		t.Errorf("DELETE = %d", rec.Code)
	}
	if got, _ := st.Devices(ctx); len(got) != 0 {
		t.Errorf("devices after DELETE = %v", got)
	}
	// Removing again is fine: the device is gone either way.
	if rec := do(h, "DELETE", "/v1/devices/3F2504E0-4F89-11D3-9A0C-0305E82C3301", "", ""); rec.Code != http.StatusNoContent {
		t.Errorf("second DELETE = %d", rec.Code)
	}
}

func TestDeviceRefusals(t *testing.T) {
	h, st, _ := newPushServer(t)
	good := `{"token":"` + testToken + `","environment":"production"}`
	cases := []struct {
		path, contentType, body string
		status                  int
		code                    string
	}{
		{"/v1/devices/phone", "text/plain", good, 415, "json_required"},
		{"/v1/devices/" + strings.Repeat("a", 65), "application/json", good, 400, "bad_device_id"},
		{"/v1/devices/ph.one", "application/json", good, 400, "bad_device_id"},
		{"/v1/devices/phone", "application/json", `{"token":"` + testToken + `"}`, 400, "bad_environment"},
		{"/v1/devices/phone", "application/json", `{"token":"` + testToken + `","environment":"staging"}`, 400, "bad_environment"},
		{"/v1/devices/phone", "application/json", `{"token":"xyz","environment":"sandbox"}`, 400, "bad_token"},
		{"/v1/devices/phone", "application/json", `{"token":"` + testToken[:62] + `","environment":"sandbox"}`, 400, "bad_token"},
		{"/v1/devices/phone", "application/json", `{"token":"` + testToken + `","environment":"sandbox","name":"x"}`, 400, "bad_request"},
		{"/v1/devices/phone", "application/json", good + good, 400, "bad_request"},
		{"/v1/devices/phone", "application/json", `{"token":"` + strings.Repeat("a", 5000) + `"}`, 413, "body_too_large"},
	}
	for _, c := range cases {
		rec := do(h, "PUT", c.path, c.contentType, c.body)
		if rec.Code != c.status || errorCode(rec) != c.code {
			t.Errorf("PUT %s %.60s = %d %s, want %d %s", c.path, c.body, rec.Code, errorCode(rec), c.status, c.code)
		}
	}
	if rec := do(h, "DELETE", "/v1/devices/ph.one", "", ""); rec.Code != 400 {
		t.Errorf("DELETE with a bad id = %d", rec.Code)
	}
	if got, _ := st.Devices(context.Background()); len(got) != 0 {
		t.Errorf("a refused request stored %v", got)
	}
}

func TestMuteEndpoint(t *testing.T) {
	h, st, logs := newPushServer(t)
	ctx := context.Background()
	if rec := do(h, "POST", "/v1/mute", "application/json", `{"sender":"Pat Loud <Pat.Loud@Example.com>"}`); rec.Code != http.StatusNoContent {
		t.Fatalf("POST = %d %s", rec.Code, rec.Body)
	}
	if muted, _ := st.Muted(ctx, "pat.loud@example.com"); !muted {
		t.Error("the sender was not muted")
	}
	for _, body := range []string{`{"sender":""}`, `{"sender":"not an address"}`, `{"sender":"a@` + strings.Repeat("b", 600) + `.example.com"}`} {
		if rec := do(h, "POST", "/v1/mute", "application/json", body); rec.Code != 400 || errorCode(rec) != "bad_sender" {
			t.Errorf("%.40s = %d %s", body, rec.Code, errorCode(rec))
		}
	}
	if rec := do(h, "POST", "/v1/mute", "application/x-www-form-urlencoded", `sender=x@example.com`); rec.Code != 415 {
		t.Errorf("a form post = %d, want 415", rec.Code)
	}
	if strings.Contains(strings.ToLower(logs.String()), "pat.loud") {
		t.Errorf("logs hold the address:\n%s", logs)
	}
}

func TestNotifiedList(t *testing.T) {
	h, st, _ := newPushServer(t)
	ctx := context.Background()
	for _, n := range []store.Notified{
		{MessageID: "old", Level: "normal", Reason: "wrote_to", At: testNow.Add(-8 * 24 * time.Hour)},
		{MessageID: "m1", Level: "time_sensitive", Reason: "vip", At: testNow.Add(-3 * 24 * time.Hour)},
		{MessageID: "m2", Level: "normal", Reason: "sign_in_code", At: testNow.Add(-time.Hour)},
	} {
		st.RecordNotified(ctx, n)
	}
	get := func(query string) (int, NotifiedList, string) {
		rec := do(h, "GET", "/v1/notified"+query, "", "")
		var l NotifiedList
		json.Unmarshal(rec.Body.Bytes(), &l)
		return rec.Code, l, rec.Body.String()
	}
	ids := func(l NotifiedList) []string {
		var out []string
		for _, n := range l.Notified {
			out = append(out, n.MessageID)
		}
		return out
	}

	code, l, raw := get("")
	if code != 200 || !slices.Equal(ids(l), []string{"m1", "m2"}) || !l.Since.Equal(testNow.Add(-7*24*time.Hour)) {
		t.Errorf("default = %d %s", code, raw)
	}
	if want := `{"message_id":"m1","level":"time_sensitive","reason":"vip","at":"2026-12-05T12:00:00Z"}`; !strings.Contains(raw, want) {
		t.Errorf("body = %s, want an entry like %s", raw, want)
	}
	if _, l, _ := get("?since=2026-12-08T00:00:00Z"); !slices.Equal(ids(l), []string{"m2"}) {
		t.Errorf("since today = %v", ids(l))
	}
	// Earlier than a week is a week.
	if _, l, _ := get("?since=2020-01-01T00:00:00Z"); !slices.Equal(ids(l), []string{"m1", "m2"}) {
		t.Errorf("since 2020 = %v", ids(l))
	}
	if code, l, raw := get("?since=2027-01-01T00:00:00Z"); code != 200 || l.Notified == nil || len(l.Notified) != 0 {
		t.Errorf("since the future = %d %s, want an empty list", code, raw)
	}
	if code, _, _ := get("?since=yesterday"); code != 400 {
		t.Errorf("a bad since = %d, want 400", code)
	}
}
