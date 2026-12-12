package server

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/auth"
	"github.com/ky1ejs/pillar/service/internal/auth/authtest"
)

type fakeAuth struct {
	err      error
	signedIn bool
	codes    []string
}

func (f *fakeAuth) SignIn(_ context.Context, code string) error {
	f.codes = append(f.codes, code)
	return f.err
}
func (f *fakeAuth) SignedIn() bool { return f.signedIn }

func postCode(h http.Handler, contentType, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, "/v1/auth/code", strings.NewReader(body))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func getStatus(t *testing.T, h http.Handler) AuthStatus {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/auth/status", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("status endpoint = %d", rec.Code)
	}
	var s AuthStatus
	if err := json.Unmarshal(rec.Body.Bytes(), &s); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestAuthNotConfigured(t *testing.T) {
	h := New("dev", time.Now(), time.Now)
	if s := getStatus(t, h); s.Configured || s.SignedIn {
		t.Errorf("status = %+v", s)
	}
	if rec := postCode(h, "application/json", `{"code":"c"}`); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("POST code = %d, want 503", rec.Code)
	}
}

func TestAuthStatus(t *testing.T) {
	f := &fakeAuth{}
	h := New("dev", time.Now(), time.Now, WithAuth(f, nil))
	if s := getStatus(t, h); !s.Configured || s.SignedIn {
		t.Errorf("signed out: status = %+v", s)
	}
	f.signedIn = true
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/auth/status", nil))
	if got := strings.TrimSpace(rec.Body.String()); got != `{"configured":true,"signed_in":true}` {
		t.Errorf("body = %s", got)
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Error("status is cacheable")
	}
}

func TestPostCodeRefusesBadRequests(t *testing.T) {
	f := &fakeAuth{}
	h := New("dev", time.Now(), time.Now, WithAuth(f, nil))
	for _, c := range []struct {
		name, contentType, body string
		want                    int
	}{
		{"form post", "application/x-www-form-urlencoded", "code=c", http.StatusUnsupportedMediaType},
		{"text", "text/plain", `{"code":"c"}`, http.StatusUnsupportedMediaType},
		{"no content type", "", `{"code":"c"}`, http.StatusUnsupportedMediaType},
		{"oversized", "application/json", `{"code":"` + strings.Repeat("a", maxCodeBody) + `"}`, http.StatusRequestEntityTooLarge},
		{"oversized padding", "application/json", `{"code":"c"}` + strings.Repeat(" ", maxCodeBody), http.StatusRequestEntityTooLarge},
		{"not json", "application/json", `code`, http.StatusBadRequest},
		{"unknown field", "application/json", `{"code":"c","redirect_uri":"https://evil.example"}`, http.StatusBadRequest},
		{"two objects", "application/json", `{"code":"c"}{"code":"d"}`, http.StatusBadRequest},
		{"empty code", "application/json", `{"code":""}`, http.StatusBadRequest},
		{"no code", "application/json", `{}`, http.StatusBadRequest},
		{"long code", "application/json", `{"code":"` + strings.Repeat("a", maxCodeLen+1) + `"}`, http.StatusBadRequest},
		{"control characters", "application/json", `{"code":"a\nb"}`, http.StatusBadRequest},
	} {
		if rec := postCode(h, c.contentType, c.body); rec.Code != c.want {
			t.Errorf("%s: status = %d, want %d (%s)", c.name, rec.Code, c.want, rec.Body)
		}
	}
	if len(f.codes) != 0 {
		t.Errorf("bad requests reached SignIn: %d", len(f.codes))
	}
	if rec := postCode(h, "application/json; charset=utf-8", `{"code":"4/0-made-up"}`); rec.Code != http.StatusOK {
		t.Errorf("good request: status = %d", rec.Code)
	}
	if len(f.codes) != 1 || f.codes[0] != "4/0-made-up" {
		t.Errorf("codes = %v", f.codes)
	}
}

func TestPostCodeMapsErrors(t *testing.T) {
	for _, c := range []struct {
		err   error
		want  int
		label string
	}{
		{nil, http.StatusOK, ""},
		{auth.ErrCodeReplayed, http.StatusConflict, "code_already_used"},
		{auth.ErrTooManyCodes, http.StatusTooManyRequests, "too_many_attempts"},
		{auth.ErrCodeRejected, http.StatusBadRequest, "code_rejected"},
		{auth.ErrScopeRefused, http.StatusForbidden, "scope_refused"},
		{auth.ErrAccountRefused, http.StatusForbidden, "account_refused"},
		{auth.ErrNoRefreshToken, http.StatusBadGateway, "no_refresh_token"},
		{errors.New("network down"), http.StatusBadGateway, "sign_in_failed"},
	} {
		h := New("dev", time.Now(), time.Now, WithAuth(&fakeAuth{err: c.err}, nil))
		rec := postCode(h, "application/json", `{"code":"c"}`)
		if rec.Code != c.want {
			t.Errorf("%v: status = %d, want %d", c.err, rec.Code, c.want)
		}
		var e AuthError
		json.Unmarshal(rec.Body.Bytes(), &e)
		if e.Error != c.label {
			t.Errorf("%v: error = %q, want %q", c.err, e.Error, c.label)
		}
	}
}

// End to end through a real session and a fake Google: sign in, replay,
// refuse a wide grant, and never log a code, token or address.
func TestSignInEndToEndLogsNoSecrets(t *testing.T) {
	g := authtest.New(t)
	key := make([]byte, 32)
	rand.Read(key)
	store, err := auth.NewStore(filepath.Join(t.TempDir(), "google-token.json"), key, authtest.Account)
	if err != nil {
		t.Fatal(err)
	}
	var logs bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	session := auth.NewSession(g.Client(), store, log, time.Now)
	h := New("dev", time.Now(), time.Now, WithAuth(session, log))

	const code = "4/0-made-up-server-code-first"
	if rec := postCode(h, "application/json", fmt.Sprintf(`{"code":%q}`, code)); rec.Code != http.StatusOK {
		t.Fatalf("sign-in = %d %s", rec.Code, rec.Body)
	}
	if s := getStatus(t, h); !s.SignedIn {
		t.Error("status says signed out after sign-in")
	}
	if rec := postCode(h, "application/json", fmt.Sprintf(`{"code":%q}`, code)); rec.Code != http.StatusConflict {
		t.Errorf("replay = %d, want 409", rec.Code)
	}
	if n := g.Calls("authorization_code"); n != 1 {
		t.Errorf("exchanges = %d, want 1", n)
	}
	if _, err := session.AccessToken(context.Background()); err != nil {
		t.Fatal(err)
	}
	session.Invalidate()
	if _, err := session.AccessToken(context.Background()); err != nil {
		t.Fatal(err)
	}

	g.Lock()
	g.Scope += " https://mail.google.com/"
	g.Refresh = "refresh-token-fake-wide"
	g.Unlock()
	if rec := postCode(h, "application/json", `{"code":"4/0-made-up-server-code-wide"}`); rec.Code != http.StatusForbidden {
		t.Errorf("wide grant = %d, want 403", rec.Code)
	}
	g.Lock()
	g.ExchangeError = "temporarily_unavailable"
	g.Unlock()
	if rec := postCode(h, "application/json", `{"code":"4/0-made-up-server-code-down"}`); rec.Code != http.StatusBadGateway {
		t.Errorf("Google down = %d, want 502", rec.Code)
	}

	g.Lock()
	issued := append([]string{}, g.Issued...)
	g.Unlock()
	if len(issued) == 0 || logs.Len() == 0 {
		t.Fatal("nothing issued or nothing logged; the check below would prove nothing")
	}
	secrets := append(issued, code, "made-up-server-code", "refresh-token-fake", authtest.ClientSecret, authtest.Account)
	for _, s := range secrets {
		if strings.Contains(logs.String(), s) {
			t.Errorf("logs hold %q:\n%s", s, logs.String())
		}
	}
}
