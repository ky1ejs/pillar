package server

import (
	"bufio"
	"context"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/rules"
	"github.com/ky1ejs/pillar/service/internal/snooze"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// documentOperations reads every path and method from api/openapi.yaml's
// paths section, as "METHOD /path". The service's module has no YAML parser,
// so it reads the document's layout: a path is a key indented two spaces
// under paths, a method a key indented four. api/openapi_test.go checks the
// same list against the document parsed as OpenAPI.
func documentOperations(t *testing.T) []string {
	t.Helper()
	f, err := os.Open("../../../api/openapi.yaml")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()

	pathRe := regexp.MustCompile(`^  (/[^:\s]*):\s*$`)
	methodRe := regexp.MustCompile(`^    (get|put|post|delete|patch|head|options|trace):\s*$`)
	var ops []string
	inPaths, path := false, ""
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		switch {
		case line == "paths:":
			inPaths = true
		case inPaths && line != "" && !strings.HasPrefix(line, " ") && !strings.HasPrefix(line, "#"):
			inPaths = false // the next top-level key
		case !inPaths:
		case pathRe.MatchString(line):
			path = pathRe.FindStringSubmatch(line)[1]
		case methodRe.MatchString(line) && path != "":
			ops = append(ops, strings.ToUpper(methodRe.FindStringSubmatch(line)[1])+" "+path)
		}
	}
	if err := sc.Err(); err != nil {
		t.Fatal(err)
	}
	return ops
}

// TestEveryDocumentedOperationHasARoute sends a request to each path and
// method in api/openapi.yaml, with each path parameter filled in, and checks
// the handler New returns serves it: the answer is not the mux's own 404 or
// 405. None of these endpoints answers 404 or 405 itself.
func TestEveryDocumentedOperationHasARoute(t *testing.T) {
	ops := documentOperations(t)
	// The ten the document holds today (api/openapi_test.go), so a reader
	// that stops finding them fails here rather than passing on nothing.
	for _, want := range []string{
		"GET /healthz", "GET /v1/auth/status", "POST /v1/auth/code",
		"PUT /v1/devices/{id}", "DELETE /v1/devices/{id}", "POST /v1/mute", "GET /v1/notified",
		"PUT /v1/snoozes/{threadId}", "DELETE /v1/snoozes/{threadId}", "GET /v1/snoozes",
	} {
		if !slices.Contains(ops, want) {
			t.Errorf("the document's operations %v lack %s", ops, want)
		}
	}

	param := regexp.MustCompile(`\{[^}]+\}`)
	h := New("dev", testNow, time.Now)
	for _, op := range ops {
		method, path, _ := strings.Cut(op, " ")
		req := httptest.NewRequest(method, param.ReplaceAllString(path, "x1"), strings.NewReader(`{}`))
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code == http.StatusNotFound || rec.Code == http.StatusMethodNotAllowed {
			t.Errorf("%s: %d %q, want a route", op, rec.Code, rec.Body.String())
		}
	}
}

// TestRepeatedSinceReadsTheFirst: the generated routes refuse a query
// parameter given twice; GET /v1/notified has always read the first.
func TestRepeatedSinceReadsTheFirst(t *testing.T) {
	h, _, _ := newPushServer(t)
	rec := do(h, "GET", "/v1/notified?since=2026-12-08T00:00:00Z&since=yesterday", "", "")
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"since":"2026-12-08T00:00:00Z"`) {
		t.Errorf("= %d %s, want 200 from 2026-12-08", rec.Code, rec.Body.String())
	}
	rec = do(h, "GET", "/v1/notified?since=yesterday&since=2026-12-08T00:00:00Z", "", "")
	if rec.Code != http.StatusBadRequest || errorCode(rec) != "bad_since" {
		t.Errorf("a bad first since = %d %s, want 400 bad_since", rec.Code, rec.Body.String())
	}
}

// TestParamErrorRefusesAsTheHandlers: a path parameter that fails to bind
// gets the refusal the handler gives a bad value, after not_configured.
func TestParamErrorRefusesAsTheHandlers(t *testing.T) {
	answer := func(h handlers, name string) (int, string) {
		rec := httptest.NewRecorder()
		h.paramError(rec, httptest.NewRequest("GET", "/", nil), &InvalidParamFormatError{ParamName: name})
		return rec.Code, errorCode(rec)
	}
	unwired := newHandlers("dev", testNow, time.Now, options{})
	for _, name := range []string{"id", "threadId"} {
		if code, reason := answer(unwired, name); code != 503 || reason != "not_configured" {
			t.Errorf("%s, not configured = %d %s, want 503 not_configured", name, code, reason)
		}
	}

	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	log := slog.New(slog.DiscardHandler)
	wired := newHandlers("dev", testNow, time.Now, options{
		pushes: st, muter: &rules.Rules{Store: st, Log: log}, snoozes: &snooze.Scheduler{Store: st, Log: log},
	})
	for name, want := range map[string]string{"id": "bad_device_id", "threadId": "bad_thread_id", "other": "bad_request"} {
		if code, reason := answer(wired, name); code != 400 || reason != want {
			t.Errorf("%s = %d %s, want 400 %s", name, code, reason, want)
		}
	}
	rec := httptest.NewRecorder()
	wired.paramError(rec, httptest.NewRequest("GET", "/", nil), &RequiredParamError{ParamName: "id"})
	if rec.Code != 400 || errorCode(rec) != "bad_request" {
		t.Errorf("another error = %d %s, want 400 bad_request", rec.Code, rec.Body.String())
	}
}
