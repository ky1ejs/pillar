package server

import (
	"bytes"
	"context"
	"image"
	"image/png"
	"log/slog"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/textproto"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/reports"
	"github.com/ky1ejs/pillar/service/internal/store"
)

const reportJSON = `{"id":"19DE9A9B-DB9A-4B3A-A716-AA58EB9649B9","createdAt":"2026-12-12T09:30:00Z",
"description":"made up","categories":[],"reporter":{"id":"anonymous","displayName":"Anonymous"},
"deviceInfo":{"systemName":"iOS","systemVersion":"26.1","model":"iPhone","localizedModel":"iPhone"},"attachments":[]}`

func reportsHandler(t *testing.T) (http.Handler, string) {
	t.Helper()
	root := t.TempDir()
	st, err := store.Open(context.Background(), filepath.Join(root, "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	dir := filepath.Join(root, "reports")
	log := slog.New(slog.DiscardHandler)
	in := &reports.Intake{Dir: dir, Store: st, Log: log, Now: time.Now}
	return New("dev", time.Now(), time.Now, WithReports(in, st, dir, log)), dir
}

// reportBody is a Bugger-shaped request with these files, each declared
// image/png.
func reportBody(t *testing.T, files ...[]byte) (string, []byte) {
	var b bytes.Buffer
	mw := multipart.NewWriter(&b)
	h := textproto.MIMEHeader{}
	h.Set("Content-Disposition", `form-data; name="report"; filename="report.json"`)
	h.Set("Content-Type", "application/json")
	p, _ := mw.CreatePart(h)
	p.Write([]byte(reportJSON))
	for _, f := range files {
		h := textproto.MIMEHeader{}
		h.Set("Content-Disposition", `form-data; name="attachment"; filename="../../x.html"`)
		h.Set("Content-Type", "image/png")
		p, _ := mw.CreatePart(h)
		p.Write(f)
	}
	mw.Close()
	return mw.FormDataContentType(), b.Bytes()
}

func post(h http.Handler, ctype string, body []byte) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, "/v1/reports", bytes.NewReader(body))
	req.Header.Set("Content-Type", ctype)
	req.Header.Set("X-Pillar-Client", "bugger")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func get(h http.Handler, path string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
	return rec
}

func TestReportUploadAndScreenshot(t *testing.T) {
	h, _ := reportsHandler(t)
	var img bytes.Buffer
	png.Encode(&img, image.NewGray(image.Rect(0, 0, 2, 2)))

	ctype, body := reportBody(t, img.Bytes(), []byte("<html>not an image</html>"))
	rec := post(h, ctype, body)
	if rec.Code != http.StatusCreated || strings.TrimSpace(rec.Body.String()) != `{"number":1,"screenshots":1,"skipped":1}` {
		t.Fatalf("POST = %d %s", rec.Code, rec.Body)
	}
	// The same report again: 200 with its number, so Bugger stops retrying.
	if rec := post(h, ctype, body); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"number":1`) {
		t.Fatalf("repeat POST = %d %s", rec.Code, rec.Body)
	}

	rec = get(h, "/v1/reports/1/screenshots/1")
	if rec.Code != http.StatusOK || !bytes.Equal(rec.Body.Bytes(), img.Bytes()) {
		t.Fatalf("GET = %d, %d bytes", rec.Code, rec.Body.Len())
	}
	hd := rec.Header()
	if hd.Get("Content-Type") != "image/png" || hd.Get("X-Content-Type-Options") != "nosniff" ||
		!strings.Contains(hd.Get("Content-Security-Policy"), "default-src 'none'") {
		t.Errorf("headers = %v", hd)
	}
	for _, path := range []string{
		"/v1/reports/1/screenshots/2", // the skipped attachment was never stored
		"/v1/reports/1/screenshots/0",
		"/v1/reports/2/screenshots/1",
		"/v1/reports/0/screenshots/1",
		"/v1/reports/-1/screenshots/1",
		"/v1/reports/1/screenshots/1.png",
		"/v1/reports/1/screenshots/..%2f..%2fpillar.db",
		"/v1/reports/x/screenshots/1",
	} {
		if rec := get(h, path); rec.Code != http.StatusNotFound {
			t.Errorf("GET %s = %d, want 404", path, rec.Code)
		}
	}
}

func TestReportRefusals(t *testing.T) {
	h, _ := reportsHandler(t)
	ctype, body := reportBody(t)
	for _, tc := range []struct {
		name, ctype string
		body        []byte
		status      int
		code        string
	}{
		{"json", "application/json", []byte(reportJSON), http.StatusUnsupportedMediaType, "multipart_required"},
		{"no boundary", "multipart/form-data", body, http.StatusUnsupportedMediaType, "multipart_required"},
		{"wrong boundary", "multipart/form-data; boundary=nope", body, http.StatusBadRequest, "bad_multipart"},
		{"bad report", ctype, bytes.Replace(body, []byte(`"id":"19DE`), []byte(`"id":"zzDE`), 1), http.StatusBadRequest, "bad_report"},
	} {
		rec := post(h, tc.ctype, tc.body)
		if rec.Code != tc.status || !strings.Contains(rec.Body.String(), tc.code) {
			t.Errorf("%s: %d %s, want %d %s", tc.name, rec.Code, rec.Body, tc.status, tc.code)
		}
	}

	// A declared length over the cap is refused before any of it is read.
	req := httptest.NewRequest(http.MethodPost, "/v1/reports", bytes.NewReader(body))
	req.Header.Set("Content-Type", ctype)
	req.Header.Set("X-Pillar-Client", "bugger")
	req.ContentLength = reports.MaxBody + 1
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Errorf("oversized = %d", rec.Code)
	}
	// So is a body that runs past it without saying so.
	big := make([]byte, reports.MaxBody)
	ctype, body = reportBody(t, big)
	req = httptest.NewRequest(http.MethodPost, "/v1/reports", bytes.NewReader(body))
	req.Header.Set("Content-Type", ctype)
	req.Header.Set("X-Pillar-Client", "bugger")
	req.ContentLength = -1
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge || !strings.Contains(rec.Body.String(), "body_too_large") {
		t.Errorf("streamed oversized = %d %s", rec.Code, rec.Body)
	}
}

func TestReportsNotConfigured(t *testing.T) {
	h := New("dev", time.Now(), time.Now)
	ctype, body := reportBody(t)
	if rec := post(h, ctype, body); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("POST = %d", rec.Code)
	}
	if rec := get(h, "/v1/reports/1/screenshots/1"); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("GET = %d", rec.Code)
	}
}

// A web page in a tailnet browser can't post a report or read a screenshot
// cross-site: a browser sends Origin or Sec-Fetch-Site, and can't add the
// client header without a preflight, which gets no CORS allowance.
func TestReportsRefuseBrowsers(t *testing.T) {
	h, _ := reportsHandler(t)
	ctype, body := reportBody(t)
	for _, tc := range []struct {
		name    string
		headers map[string]string
		status  int
		code    string
	}{
		{"no client header", nil, http.StatusForbidden, "client_header_required"},
		{"wrong client header", map[string]string{"X-Pillar-Client": "web"}, http.StatusForbidden, "client_header_required"},
		{"origin", map[string]string{"X-Pillar-Client": "bugger", "Origin": "http://page.example.com"}, http.StatusForbidden, "cross_site"},
		{"null origin", map[string]string{"X-Pillar-Client": "bugger", "Origin": "null"}, http.StatusForbidden, "cross_site"},
		{"sec-fetch-site", map[string]string{"X-Pillar-Client": "bugger", "Sec-Fetch-Site": "cross-site"}, http.StatusForbidden, "cross_site"},
		{"same-site", map[string]string{"X-Pillar-Client": "bugger", "Sec-Fetch-Site": "same-site"}, http.StatusForbidden, "cross_site"},
		{"native client", map[string]string{"X-Pillar-Client": "bugger"}, http.StatusCreated, `"number":1`},
	} {
		req := httptest.NewRequest(http.MethodPost, "/v1/reports", bytes.NewReader(body))
		req.Header.Set("Content-Type", ctype)
		for k, v := range tc.headers {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != tc.status || !strings.Contains(rec.Body.String(), tc.code) {
			t.Errorf("%s: %d %s, want %d %s", tc.name, rec.Code, rec.Body, tc.status, tc.code)
		}
	}

	req := httptest.NewRequest(http.MethodOptions, "/v1/reports", nil)
	req.Header.Set("Origin", "http://page.example.com")
	req.Header.Set("Access-Control-Request-Method", "POST")
	req.Header.Set("Access-Control-Request-Headers", "x-pillar-client")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code < 400 || rec.Header().Get("Access-Control-Allow-Origin") != "" || rec.Header().Get("Access-Control-Allow-Headers") != "" {
		t.Errorf("preflight = %d %v", rec.Code, rec.Header())
	}

	for _, hd := range []map[string]string{{"Sec-Fetch-Site": "cross-site"}, {"Origin": "http://page.example.com"}} {
		req := httptest.NewRequest(http.MethodGet, "/v1/reports/1/screenshots/1", nil)
		for k, v := range hd {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusForbidden {
			t.Errorf("GET with %v = %d, want 403", hd, rec.Code)
		}
	}
	// The loop's own fetch, with neither header, or a typed-in address.
	for _, hd := range []map[string]string{nil, {"Sec-Fetch-Site": "none"}} {
		req := httptest.NewRequest(http.MethodGet, "/v1/reports/1/screenshots/1", nil)
		for k, v := range hd {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusNotFound { // report 1 has no screenshots
			t.Errorf("GET with %v = %d, want 404", hd, rec.Code)
		}
	}
}

// blockingIntake holds each upload until released.
type blockingIntake struct{ entered, release chan struct{} }

func (b blockingIntake) Receive(context.Context, *multipart.Reader) (reports.Receipt, error) {
	b.entered <- struct{}{}
	<-b.release
	return reports.Receipt{Number: 1}, nil
}

func TestReportUploadsAreLimitedAtOnce(t *testing.T) {
	b := blockingIntake{make(chan struct{}, maxUploads), make(chan struct{})}
	_, dir := reportsHandler(t)
	st, _ := store.Open(context.Background(), filepath.Join(t.TempDir(), "x.db"))
	defer st.Close()
	h := New("dev", time.Now(), time.Now, WithReports(b, st, dir, slog.New(slog.DiscardHandler)))
	ctype, body := reportBody(t)
	done := make(chan int, maxUploads)
	for range maxUploads {
		go func() { done <- post(h, ctype, body).Code }()
	}
	for range maxUploads {
		<-b.entered
	}
	if rec := post(h, ctype, body); rec.Code != http.StatusTooManyRequests || !strings.Contains(rec.Body.String(), "busy") {
		t.Errorf("third upload = %d %s, want 429 busy", rec.Code, rec.Body)
	}
	close(b.release)
	for range maxUploads {
		if code := <-done; code != http.StatusCreated {
			t.Errorf("held upload = %d", code)
		}
	}
}
