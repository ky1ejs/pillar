package auth_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/auth"
	"github.com/ky1ejs/pillar/service/internal/auth/authtest"
)

// clock is a fake time.Now that tests move by hand.
type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) Now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) Add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

// syncBuffer collects logs from concurrent goroutines.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}
func (s *syncBuffer) String() string { s.mu.Lock(); defer s.mu.Unlock(); return s.b.String() }

type harness struct {
	g     *authtest.Google
	s     *auth.Session
	path  string
	key   []byte
	clock *clock
	logs  *syncBuffer
}

func newHarness(t *testing.T, allowed string) *harness {
	t.Helper()
	h := &harness{
		g:     authtest.New(t),
		path:  filepath.Join(t.TempDir(), "google-token.json"),
		key:   make([]byte, 32),
		clock: &clock{t: time.Date(2026, 3, 1, 9, 0, 0, 0, time.UTC)},
		logs:  &syncBuffer{},
	}
	rand.Read(h.key)
	store, err := auth.NewStore(h.path, h.key, allowed)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	h.s = auth.NewSession(h.g.Client(), store, log, h.clock.Now)
	t.Cleanup(func() { assertNoSecretsLogged(t, h) })
	return h
}

// assertNoSecretsLogged fails if a code, token, the client secret or the
// account's address appears in the logs (criterion 6).
func assertNoSecretsLogged(t *testing.T, h *harness) {
	t.Helper()
	logs := h.logs.String()
	secrets := []string{"server-code", authtest.ClientSecret, authtest.Account, "refresh-token-fake", "access-token-fake", "intruder@example.com"}
	for _, s := range secrets {
		if strings.Contains(logs, s) {
			t.Errorf("logs hold %q:\n%s", s, logs)
		}
	}
}

func (h *harness) stored() bool {
	_, err := os.Stat(h.path)
	return err == nil
}

func TestSignInStoresTheRefreshToken(t *testing.T) {
	h := newHarness(t, authtest.Account)
	if h.s.SignedIn() {
		t.Fatal("signed in before any sign-in")
	}
	if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatalf("SignIn: %v", err)
	}
	if !h.s.SignedIn() {
		t.Error("not signed in after sign-in")
	}

	// The exchange is a form post with the web client's credentials and an
	// empty redirect URI.
	f := h.g.TokenForms[0]
	if f.Get("grant_type") != "authorization_code" || f.Get("code") != "server-code-1" ||
		f.Get("client_id") != authtest.ClientID || f.Get("client_secret") != authtest.ClientSecret {
		t.Errorf("exchange form = %v", f)
	}
	if v, ok := f["redirect_uri"]; !ok || len(v) != 1 || v[0] != "" {
		t.Errorf("redirect_uri = %v, want present and empty", v)
	}

	// The token is sealed for the account.
	store, _ := auth.NewStore(h.path, h.key, authtest.Account)
	if _, refresh, err := store.Load(); err != nil || refresh != "refresh-token-fake-1" {
		t.Errorf("stored token = %q, %v", refresh, err)
	}

	// The exchange's access token is used until it nears expiry.
	tok, err := h.s.AccessToken(context.Background())
	if err != nil || tok != "access-token-fake-1" {
		t.Errorf("AccessToken = %q, %v", tok, err)
	}
	if n := h.g.Calls("refresh_token"); n != 0 {
		t.Errorf("refreshed %d times with a fresh token in hand", n)
	}
}

func TestSignInRefusesScopes(t *testing.T) {
	const (
		modify  = "https://www.googleapis.com/auth/gmail.modify"
		openid  = "openid https://www.googleapis.com/auth/userinfo.email"
		profile = "https://www.googleapis.com/auth/userinfo.profile"
	)
	for name, scope := range map[string]string{
		"full mail access":       openid + " " + modify + " https://mail.google.com/",
		"settings basic":         openid + " " + modify + " https://www.googleapis.com/auth/gmail.settings.basic",
		"settings sharing":       openid + " " + modify + " https://www.googleapis.com/auth/gmail.settings.sharing",
		"another gmail scope":    openid + " " + modify + " https://www.googleapis.com/auth/gmail.send",
		"an unrelated scope":     openid + " " + modify + " " + profile + " https://www.googleapis.com/auth/drive",
		"no gmail.modify":        openid + " https://www.googleapis.com/auth/gmail.readonly",
		"only identity":          openid + " " + profile,
		"nothing at all granted": "",
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, authtest.Account)
			h.g.Scope = scope
			if err := h.s.SignIn(context.Background(), "server-code-1"); !errors.Is(err, auth.ErrScopeRefused) {
				t.Fatalf("err = %v, want ErrScopeRefused", err)
			}
			if h.stored() || h.s.SignedIn() {
				t.Error("a refused grant was stored")
			}
			if len(h.g.Revoked) != 1 || h.g.Revoked[0] != "refresh-token-fake-1" {
				t.Errorf("revoked = %v, want the refused refresh token", h.g.Revoked)
			}
		})
	}
}

func TestSignInAcceptsShortIdentityScopes(t *testing.T) {
	h := newHarness(t, authtest.Account)
	h.g.Scope = "email profile openid https://www.googleapis.com/auth/gmail.modify"
	if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatalf("SignIn: %v", err)
	}
}

func TestSignInRefusesOtherAccounts(t *testing.T) {
	t.Run("another account", func(t *testing.T) {
		h := newHarness(t, authtest.Account)
		h.g.Email = "intruder@example.com"
		if err := h.s.SignIn(context.Background(), "server-code-1"); !errors.Is(err, auth.ErrAccountRefused) {
			t.Fatalf("err = %v, want ErrAccountRefused", err)
		}
		if h.stored() {
			t.Error("another account's token was stored")
		}
		if len(h.g.Revoked) != 1 {
			t.Errorf("revoked = %v, want the refused grant", h.g.Revoked)
		}
	})
	t.Run("unverified address", func(t *testing.T) {
		h := newHarness(t, authtest.Account)
		h.g.Verified = false
		if err := h.s.SignIn(context.Background(), "server-code-1"); !errors.Is(err, auth.ErrAccountRefused) {
			t.Fatalf("err = %v, want ErrAccountRefused", err)
		}
		if h.stored() {
			t.Error("an unverified account's token was stored")
		}
	})
	t.Run("no allowed account configured", func(t *testing.T) {
		h := newHarness(t, "")
		h.g.Email = "intruder@example.com"
		if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
			t.Fatalf("with no allowed account, a verified account was refused: %v", err)
		}
	})
}

func TestSignInRefusesReplays(t *testing.T) {
	h := newHarness(t, authtest.Account)
	if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatal(err)
	}
	if err := h.s.SignIn(context.Background(), "server-code-1"); !errors.Is(err, auth.ErrCodeReplayed) {
		t.Errorf("replay: err = %v, want ErrCodeReplayed", err)
	}
	if n := h.g.Calls("authorization_code"); n != 1 {
		t.Errorf("exchanges = %d, want 1: a replay reached Google", n)
	}

	// Concurrent copies of one new code reach Google once.
	var wg sync.WaitGroup
	errs := make([]error, 8)
	for i := range errs {
		wg.Add(1)
		go func() { defer wg.Done(); errs[i] = h.s.SignIn(context.Background(), "server-code-2") }()
	}
	wg.Wait()
	ok := 0
	for _, err := range errs {
		if err == nil {
			ok++
		} else if !errors.Is(err, auth.ErrCodeReplayed) {
			t.Errorf("concurrent copy: err = %v", err)
		}
	}
	if ok != 1 || h.g.Calls("authorization_code") != 2 {
		t.Errorf("concurrent copies: %d succeeded, %d exchanges; want 1 and 2", ok, h.g.Calls("authorization_code"))
	}

	// A failed code is remembered too.
	h.g.ExchangeError = "invalid_grant"
	h.s.SignIn(context.Background(), "server-code-3")
	if err := h.s.SignIn(context.Background(), "server-code-3"); !errors.Is(err, auth.ErrCodeReplayed) {
		t.Errorf("replay of a refused code: err = %v", err)
	}

	// Codes are forgotten after CodeMemory.
	h.g.ExchangeError = ""
	h.clock.Add(auth.CodeMemory + time.Minute)
	if err := h.s.SignIn(context.Background(), "server-code-1"); errors.Is(err, auth.ErrCodeReplayed) {
		t.Error("a code was still remembered after CodeMemory")
	}
}

func TestSignInLimitsAttempts(t *testing.T) {
	h := newHarness(t, authtest.Account)
	h.g.ExchangeError = "invalid_grant"
	for i := 0; i < auth.MaxCodes; i++ {
		h.s.SignIn(context.Background(), "server-code-x"+strings.Repeat("y", i))
	}
	if err := h.s.SignIn(context.Background(), "server-code-last"); !errors.Is(err, auth.ErrTooManyCodes) {
		t.Errorf("err = %v, want ErrTooManyCodes", err)
	}
	if n := h.g.Calls("authorization_code"); n != auth.MaxCodes {
		t.Errorf("exchanges = %d, want %d", n, auth.MaxCodes)
	}
}

func TestSignInWithACodeGoogleRefuses(t *testing.T) {
	h := newHarness(t, authtest.Account)
	h.g.ExchangeError = "invalid_grant"
	if err := h.s.SignIn(context.Background(), "server-code-1"); !errors.Is(err, auth.ErrCodeRejected) {
		t.Fatalf("err = %v, want ErrCodeRejected", err)
	}
	if h.stored() || len(h.g.Revoked) != 0 {
		t.Errorf("stored = %v, revoked = %v; want neither", h.stored(), h.g.Revoked)
	}
}

func TestSignInWithNoRefreshToken(t *testing.T) {
	h := newHarness(t, authtest.Account)
	h.g.Refresh = ""
	if err := h.s.SignIn(context.Background(), "server-code-1"); !errors.Is(err, auth.ErrNoRefreshToken) {
		t.Fatalf("err = %v, want ErrNoRefreshToken", err)
	}
	if h.stored() {
		t.Error("stored something with no refresh token")
	}
	if len(h.g.Revoked) != 0 {
		t.Error("revoked the grant, which would also end any token already stored")
	}
}

func TestAccessTokenRefreshesBeforeExpiry(t *testing.T) {
	h := newHarness(t, authtest.Account)
	if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatal(err)
	}
	h.clock.Add(50 * time.Minute)
	if tok, _ := h.s.AccessToken(context.Background()); tok != "access-token-fake-1" {
		t.Errorf("at 50 minutes: token = %q, want the first", tok)
	}
	h.clock.Add(9 * time.Minute) // a minute before expiry
	tok, err := h.s.AccessToken(context.Background())
	if err != nil || tok != "access-token-fake-2" {
		t.Fatalf("near expiry: token = %q, %v; want a refreshed one", tok, err)
	}
	f := h.g.TokenForms[len(h.g.TokenForms)-1]
	if f.Get("grant_type") != "refresh_token" || f.Get("refresh_token") != "refresh-token-fake-1" || f.Get("client_secret") != authtest.ClientSecret {
		t.Errorf("refresh form = %v", f)
	}

	// Invalidate forces a refresh on the next call.
	h.s.Invalidate()
	if tok, _ := h.s.AccessToken(context.Background()); tok != "access-token-fake-3" {
		t.Errorf("after Invalidate: token = %q", tok)
	}
}

func TestSignedOutWithNoToken(t *testing.T) {
	h := newHarness(t, authtest.Account)
	for i := 0; i < 5; i++ {
		if _, err := h.s.AccessToken(context.Background()); !errors.Is(err, auth.ErrSignedOut) {
			t.Fatalf("err = %v, want ErrSignedOut", err)
		}
	}
	if len(h.g.TokenForms) != 0 {
		t.Errorf("made %d token requests while signed out", len(h.g.TokenForms))
	}
}

func TestSignedOutWithAnUnreadableToken(t *testing.T) {
	h := newHarness(t, authtest.Account)
	other := make([]byte, 32)
	rand.Read(other)
	wrong, _ := auth.NewStore(h.path, other, authtest.Account)
	wrong.Save(authtest.Account, "refresh-token-fake-x", "")
	if _, err := h.s.AccessToken(context.Background()); !errors.Is(err, auth.ErrSignedOut) || !errors.Is(err, auth.ErrTokenUnreadable) {
		t.Errorf("err = %v, want ErrSignedOut and ErrTokenUnreadable", err)
	}
	if h.s.SignedIn() {
		t.Error("signed in with a token this key can't open")
	}
}

// While signed out, a worker idles on Wait rather than calling Google in a
// loop, and resumes when a sign-in stores a new token.
func TestSignedOutAfterInvalidGrantIdlesUntilSignIn(t *testing.T) {
	h := newHarness(t, authtest.Account)
	if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatal(err)
	}
	h.g.RefreshError = "invalid_grant"
	h.s.Invalidate()
	if _, err := h.s.AccessToken(context.Background()); !errors.Is(err, auth.ErrSignedOut) {
		t.Fatalf("err = %v, want ErrSignedOut", err)
	}
	if h.s.SignedIn() {
		t.Error("SignedIn after invalid_grant")
	}

	// A worker in the pattern the change feed and snooze scheduler follow.
	var attempts int
	got := make(chan string, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go func() {
		for {
			attempts++
			tok, err := h.s.AccessToken(ctx)
			if errors.Is(err, auth.ErrSignedOut) {
				if err := h.s.Wait(ctx); err != nil {
					got <- "wait: " + err.Error()
					return
				}
				continue
			}
			got <- tok
			return
		}
	}()

	time.Sleep(100 * time.Millisecond)
	if n := h.g.Calls("refresh_token"); n != 1 {
		t.Errorf("refresh requests while signed out = %d, want the 1 that found the token dead", n)
	}
	select {
	case v := <-got:
		t.Fatalf("worker returned while signed out: %q", v)
	default:
	}

	h.g.Lock()
	h.g.RefreshError = ""
	h.g.Refresh = "refresh-token-fake-2"
	h.g.Unlock()
	if err := h.s.SignIn(context.Background(), "server-code-2"); err != nil {
		t.Fatal(err)
	}
	select {
	case v := <-got:
		if !strings.HasPrefix(v, "access-token-fake-") {
			t.Errorf("worker got %q", v)
		}
	case <-ctx.Done():
		t.Fatal("worker didn't resume after sign-in")
	}
	if attempts != 2 {
		t.Errorf("worker tried %d times, want 2: one signed out, one after sign-in", attempts)
	}
}

func TestWaitReturnsAtOnceWhenSignedInAndEndsWithContext(t *testing.T) {
	h := newHarness(t, authtest.Account)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := h.s.Wait(ctx); !errors.Is(err, context.Canceled) {
		t.Errorf("signed out, cancelled: err = %v", err)
	}
	h.s.SignIn(context.Background(), "server-code-1")
	if err := h.s.Wait(context.Background()); err != nil {
		t.Errorf("signed in: err = %v", err)
	}
}

func TestErrorsHoldNoSecrets(t *testing.T) {
	h := newHarness(t, authtest.Account)
	h.g.ExchangeError = "server_error"
	err := h.s.SignIn(context.Background(), "server-code-1")
	if err == nil {
		t.Fatal("SignIn succeeded against a failing token endpoint")
	}
	for _, s := range []string{"server-code", authtest.ClientSecret, h.g.URL} {
		if strings.Contains(err.Error(), s) {
			t.Errorf("error %q holds %q", err, s)
		}
	}
}

// sessionWith returns another session on the harness's store and logs, with
// its Google client changed by edit.
func (h *harness) sessionWith(t *testing.T, edit func(*auth.Google)) *auth.Session {
	t.Helper()
	c := h.g.Client()
	edit(c)
	store, err := auth.NewStore(h.path, h.key, authtest.Account)
	if err != nil {
		t.Fatal(err)
	}
	return auth.NewSession(c, store, slog.New(slog.NewJSONHandler(h.logs, nil)), h.clock.Now)
}

// A transient failure during a repeat sign-in keeps the working grant: only
// a refused scope or account is a reason to revoke it.
func TestTransientSignInFailureKeepsTheStoredToken(t *testing.T) {
	down := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer down.Close()

	h := newHarness(t, authtest.Account)
	s := h.sessionWith(t, func(c *auth.Google) { c.UserinfoURL = down.URL })

	// With nothing stored, the unchecked grant is revoked.
	if err := s.SignIn(context.Background(), "server-code-1"); err == nil {
		t.Fatal("sign-in succeeded with userinfo down")
	}
	if len(h.g.Revoked) != 1 || h.stored() {
		t.Fatalf("nothing stored: revoked = %v, stored = %v; want revoked and nothing stored", h.g.Revoked, h.stored())
	}

	// With a working token stored, it isn't.
	if err := h.s.SignIn(context.Background(), "server-code-2"); err != nil {
		t.Fatal(err)
	}
	h.g.Lock()
	h.g.Refresh = "refresh-token-fake-2"
	h.g.Unlock()
	if err := s.SignIn(context.Background(), "server-code-3"); err == nil || errors.Is(err, auth.ErrAccountRefused) {
		t.Fatalf("err = %v, want a transient error", err)
	}
	if len(h.g.Revoked) != 1 {
		t.Errorf("revoked = %v: a transient failure revoked the working grant", h.g.Revoked)
	}
	store, _ := auth.NewStore(h.path, h.key, authtest.Account)
	if _, refresh, err := store.Load(); err != nil || refresh != "refresh-token-fake-1" {
		t.Errorf("stored token = %q, %v; want the first one kept", refresh, err)
	}
}

// Status, Wait and Invalidate never wait on a refresh in flight.
func TestSignedInDoesNotWaitOnARefresh(t *testing.T) {
	release := make(chan struct{})
	slow := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		<-release
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer slow.Close()
	defer close(release)

	h := newHarness(t, authtest.Account)
	if err := h.s.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatal(err)
	}
	s := h.sessionWith(t, func(c *auth.Google) { c.TokenURL = slow.URL })
	started := make(chan struct{})
	go func() {
		close(started)
		s.AccessToken(context.Background())
	}()
	<-started
	time.Sleep(50 * time.Millisecond) // let the refresh reach the server

	done := make(chan bool, 1)
	go func() {
		s.Invalidate()
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		done <- s.SignedIn() && s.Wait(ctx) == nil
	}()
	select {
	case ok := <-done:
		if !ok {
			t.Error("not signed in with a working token stored")
		}
	case <-time.After(time.Second):
		t.Fatal("SignedIn, Wait or Invalidate waited on the refresh in flight")
	}
}
