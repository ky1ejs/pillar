package server

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/snooze"
	"github.com/ky1ejs/pillar/service/internal/store"
)

func newSnoozeServer(t *testing.T) (http.Handler, *store.Store) {
	t.Helper()
	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	log := slog.New(slog.DiscardHandler)
	sc := &snooze.Scheduler{Store: st, Log: log}
	return New("dev", testNow, func() time.Time { return testNow }, WithSnoozes(sc, log)), st
}

func TestSnoozeEndpoints(t *testing.T) {
	h, st := newSnoozeServer(t)
	put := func(thread, at string) int {
		return do(h, "PUT", "/v1/snoozes/"+thread, "application/json", `{"return_at":"`+at+`"}`).Code
	}
	if c := put("18c0ffee", "2026-12-09T08:30:00+01:00"); c != http.StatusNoContent {
		t.Fatalf("PUT = %d", c)
	}
	if c := put("18c0ffee", "2026-12-09T07:30:00.75Z"); c != http.StatusNoContent { // the same instant
		t.Fatalf("repeat = %d", c)
	}
	if z, _, _ := st.GetSnooze(context.Background(), "18c0ffee"); !z.ReturnAt.Equal(time.Date(2026, 12, 9, 7, 30, 0, 0, time.UTC)) {
		t.Errorf("stored %v", z.ReturnAt)
	}
	put("18c0ffef", "2026-12-08T13:00:00Z")
	ctx := context.Background()
	z, _, err := st.GetSnooze(ctx, "18c0ffef")
	if err != nil {
		t.Fatal(err)
	}
	if ok, err := st.AdvanceSnooze(ctx, z, store.SnoozeSnoozed, "", testNow); err != nil || !ok {
		t.Fatalf("advance applied schedule: %t %v", ok, err)
	}
	// A time in the past is taken: it returns at once.
	if c := put("18c0fff0", "2020-01-01T00:00:00Z"); c != http.StatusNoContent {
		t.Errorf("past time = %d", c)
	}
	do(h, "DELETE", "/v1/snoozes/18c0fff0", "", "")

	rec := do(h, "GET", "/v1/snoozes", "", "")
	var list SnoozeList
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil || rec.Code != http.StatusOK {
		t.Fatalf("GET = %d %s", rec.Code, rec.Body)
	}
	want := `{"cancelling_thread_ids":["18c0fff0"],"snoozes":[{"thread_id":"18c0ffef","return_at":"2026-12-08T13:00:00Z","applied":true},{"thread_id":"18c0ffee","return_at":"2026-12-09T07:30:00Z","applied":false}]}`
	if strings.TrimSpace(rec.Body.String()) != want {
		t.Errorf("GET = %s\nwant  %s", rec.Body, want)
	}

	if c := do(h, "DELETE", "/v1/snoozes/18c0ffee", "", "").Code; c != http.StatusNoContent {
		t.Errorf("DELETE = %d", c)
	}
	if c := do(h, "DELETE", "/v1/snoozes/18c0ffee", "", "").Code; c != http.StatusNoContent {
		t.Errorf("second DELETE = %d", c)
	}
	// Cancels owed to the scheduler are separate from schedules due to return.
	if z, _, _ := st.GetSnooze(context.Background(), "18c0ffee"); z.State != store.SnoozeCancelled {
		t.Errorf("row = %+v, want a cancel owed", z)
	}
	rec = do(h, "GET", "/v1/snoozes", "", "")
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil || len(list.Snoozes) != 1 ||
		list.Snoozes[0].ThreadID != "18c0ffef" || list.CancellingThreadIds == nil ||
		strings.Join(*list.CancellingThreadIds, ",") != "18c0fff0,18c0ffee" {
		t.Errorf("GET after cancel = %s", rec.Body)
	}
}

func TestSnoozeRefusals(t *testing.T) {
	h, st := newSnoozeServer(t)
	cases := []struct {
		method, path, ctype, body string
		status                    int
		code                      string
	}{
		{"PUT", "/v1/snoozes/t1", "application/json", `{"return_at":"2026-12-09T08:30:00"}`, 400, "bad_return_at"}, // no offset
		{"PUT", "/v1/snoozes/t1", "application/json", `{"return_at":"tomorrow"}`, 400, "bad_return_at"},
		{"PUT", "/v1/snoozes/t1", "application/json", `{"return_at":""}`, 400, "bad_return_at"},
		{"PUT", "/v1/snoozes/t1", "application/json", `{"return_at":"2026-12-09T08:30:00Z","x":1}`, 400, "bad_request"},
		{"PUT", "/v1/snoozes/t1", "application/json", `{"return_at":"2026-12-09T08:30:00Z"}{}`, 400, "bad_request"},
		{"PUT", "/v1/snoozes/t1", "text/plain", `{"return_at":"2026-12-09T08:30:00Z"}`, 415, "json_required"},
		{"PUT", "/v1/snoozes/t1", "application/json", `{"return_at":"` + strings.Repeat("9", 2000) + `"}`, 413, "body_too_large"},
		{"PUT", "/v1/snoozes/" + strings.Repeat("a", 65), "application/json", `{"return_at":"2026-12-09T08:30:00Z"}`, 400, "bad_thread_id"},
		{"PUT", "/v1/snoozes/a.b", "application/json", `{"return_at":"2026-12-09T08:30:00Z"}`, 400, "bad_thread_id"},
		{"PUT", "/v1/snoozes/a%2Fb", "application/json", `{"return_at":"2026-12-09T08:30:00Z"}`, 400, "bad_thread_id"},
		{"DELETE", "/v1/snoozes/a%20b", "", "", 400, "bad_thread_id"},
	}
	for _, c := range cases {
		rec := do(h, c.method, c.path, c.ctype, c.body)
		if rec.Code != c.status || errorCode(rec) != c.code {
			t.Errorf("%s %s %s = %d %q, want %d %q", c.method, c.path, c.body, rec.Code, errorCode(rec), c.status, c.code)
		}
	}
	if got, _ := st.Snoozes(context.Background()); len(got) != 0 {
		t.Errorf("a refusal stored %+v", got)
	}
}

func TestSnoozeEndpointsNotConfigured(t *testing.T) {
	h := New("dev", testNow, time.Now)
	for _, r := range [][2]string{{"PUT", "/v1/snoozes/t1"}, {"DELETE", "/v1/snoozes/t1"}, {"GET", "/v1/snoozes"}} {
		if rec := do(h, r[0], r[1], "application/json", `{}`); rec.Code != http.StatusServiceUnavailable {
			t.Errorf("%s %s = %d, want 503", r[0], r[1], rec.Code)
		}
	}
}
