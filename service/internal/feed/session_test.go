package feed

import (
	"context"
	"crypto/rand"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/auth"
	"github.com/ky1ejs/pillar/service/internal/auth/authtest"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/token"
)

// The feed polls Gmail with the sign-in's tokens: signed out it reaches
// neither Google nor Gmail, and after a sign-in it polls with the access
// token Google handed out.
func TestFeedPollsWithTheSessionsToken(t *testing.T) {
	h := newHarness(t)
	google := authtest.New(t)
	google.Access = gmailtest.AccessToken
	key := make([]byte, 32)
	rand.Read(key)
	tokens, err := auth.NewStore(filepath.Join(t.TempDir(), "google-token.json"), key, authtest.Account)
	if err != nil {
		t.Fatal(err)
	}
	session := auth.NewSession(google.Client(), tokens, slog.New(slog.DiscardHandler), time.Now)

	f := h.feed()
	f.Gmail = gmail.New(h.gmail.Client(), h.gmail.BaseURL(), session)
	if err := f.Poll(context.Background()); !errors.Is(err, token.ErrSignedOut) {
		t.Fatalf("signed out: poll err = %v, want token.ErrSignedOut", err)
	}
	if n := len(h.gmail.Calls()); n != 0 || len(google.TokenForms) != 0 {
		t.Errorf("signed out: %d Gmail calls, %d token calls; want none", n, len(google.TokenForms))
	}

	if err := session.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatal(err)
	}
	if err := f.Poll(context.Background()); err != nil {
		t.Fatalf("signed in: poll: %v", err)
	}
	if got := h.storedHistoryID(); got != h.gmail.HistoryID() {
		t.Errorf("stored history id = %q, want %q", got, h.gmail.HistoryID())
	}
}

// sessionFeed is a feed over a fake Gmail, authorised by a Session signed in
// to a fake Google. Google hands out access as the access token.
func sessionFeed(t *testing.T, access string) (*harness, *Feed, *auth.Session, *authtest.Google, *auth.Store) {
	t.Helper()
	h := newHarness(t)
	google := authtest.New(t)
	google.Access = access
	key := make([]byte, 32)
	rand.Read(key)
	store, err := auth.NewStore(filepath.Join(t.TempDir(), "google-token.json"), key, authtest.Account)
	if err != nil {
		t.Fatal(err)
	}
	session := auth.NewSession(google.Client(), store, slog.New(slog.DiscardHandler), time.Now)
	f := h.feed()
	f.Gmail = gmail.New(h.gmail.Client(), h.gmail.BaseURL(), session)
	if err := session.SignIn(context.Background(), "server-code-1"); err != nil {
		t.Fatal(err)
	}
	return h, f, session, google, store
}

func setAccess(g *authtest.Google, access string) {
	g.Lock()
	defer g.Unlock()
	g.Access = access
}

func setRefreshError(g *authtest.Google, code string) {
	g.Lock()
	defer g.Unlock()
	g.RefreshError = code
}

// A token endpoint that is down is a passing failure: the feed backs off as
// for any retryable error, doubling, and logs one line per step. Once the
// endpoint is back the feed polls normally.
func TestTokenEndpointOutageBacksOff(t *testing.T) {
	h, f, _, google, store := sessionFeed(t, gmailtest.AccessToken)
	h.poll() // seeds the history id
	h.gmail.Deliver(msg("out1", "INBOX"))

	// A second session on the same store, an hour on, so its cached token
	// is due for a refresh; Google's token endpoint answers 503.
	var status = http.StatusServiceUnavailable
	var mu sync.Mutex
	endpoint := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		s := status
		mu.Unlock()
		if s != http.StatusOK {
			w.WriteHeader(s)
			return
		}
		google.Server.Config.Handler.ServeHTTP(w, r)
	}))
	defer endpoint.Close()
	g := google.Client()
	g.TokenURL = endpoint.URL + "/token"
	g.RevokeURL, g.UserinfoURL = endpoint.URL+"/revoke", endpoint.URL+"/userinfo"
	late := time.Now().Add(2 * time.Hour)
	f.Gmail = gmail.New(h.gmail.Client(), h.gmail.BaseURL(),
		auth.NewSession(g, store, slog.New(slog.DiscardHandler), func() time.Time { return late }))
	if err := f.Poll(context.Background()); err == nil || errors.Is(err, token.ErrSignedOut) || !gmail.Retryable(err) {
		t.Fatalf("poll err = %v, want a retryable error that is not a sign-out", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f.Interval, f.MinBackoff, f.MaxBackoff = time.Minute, time.Second, 3*time.Second
	var waits []time.Duration
	f.sleep = func(ctx context.Context, d time.Duration) error {
		waits = append(waits, d)
		if len(waits) == 4 {
			mu.Lock()
			status = http.StatusOK // the endpoint is back
			mu.Unlock()
		}
		if d == f.Interval {
			cancel()
		}
		return ctx.Err()
	}
	f.Run(ctx)
	want := []time.Duration{time.Second, 2 * time.Second, 3 * time.Second, 3 * time.Second, time.Minute}
	if !slices.Equal(waits, want) {
		t.Errorf("waits = %v, want %v", waits, want)
	}
	if n := strings.Count(h.logs.String(), "feed poll failed"); n != 4 {
		t.Errorf("%d log lines for 4 failed polls, want one each", n)
	}
	if got := h.emitted(); !slices.Equal(got, []string{"out1"}) {
		t.Errorf("emitted %v, want [out1]", got)
	}
}

// A 401 on a cached token Gmail has stopped accepting drops it: the call
// refreshes once and goes through.
func TestGmail401InvalidatesTheTokenAndRecovers(t *testing.T) {
	h, f, session, google, _ := sessionFeed(t, "rejected-access-token")
	setAccess(google, gmailtest.AccessToken)
	if err := f.Poll(context.Background()); err != nil {
		t.Fatalf("poll after a 401: %v", err)
	}
	if n := google.Calls("refresh_token"); n != 1 {
		t.Errorf("%d refreshes, want 1", n)
	}
	if !session.SignedIn() {
		t.Error("signed out after a recovered 401")
	}
	if h.storedHistoryID() == "" {
		t.Error("the poll after the 401 stored no history id")
	}
}

// A 401 that a fresh token does not cure ends the sign-in: one retry at
// most, then signed out.
func TestGmail401AfterARefreshSignsOut(t *testing.T) {
	_, f, session, google, _ := sessionFeed(t, "rejected-access-token")
	err := f.Poll(context.Background())
	var api *gmail.APIError
	if !errors.As(err, &api) || api.Status != http.StatusUnauthorized {
		t.Fatalf("poll err = %v, want a 401", err)
	}
	if n := google.Calls("refresh_token"); n != 1 {
		t.Errorf("%d refreshes, want exactly 1 (no loop)", n)
	}
	if session.SignedIn() {
		t.Error("still signed in after a 401 on a fresh token")
	}
	if err := f.Poll(context.Background()); !errors.Is(err, token.ErrSignedOut) {
		t.Errorf("next poll err = %v, want token.ErrSignedOut", err)
	}
}

// Google answering invalid_grant to the refresh after a 401 is a revoked
// grant: signed out.
func TestGmail401ThenRevokedGrantSignsOut(t *testing.T) {
	_, f, session, google, _ := sessionFeed(t, "rejected-access-token")
	setRefreshError(google, "invalid_grant")
	if err := f.Poll(context.Background()); !errors.Is(err, token.ErrSignedOut) {
		t.Fatalf("poll err = %v, want token.ErrSignedOut", err)
	}
	if session.SignedIn() {
		t.Error("still signed in after the grant was revoked")
	}
}

// A 401 never counts toward a message's skip limit.
func TestGmail401NeverCountsTowardTheLimit(t *testing.T) {
	h, f, _, google, _ := sessionFeed(t, gmailtest.AccessToken)
	h.poll()
	h.gmail.Deliver(msg("u1", "INBOX"))
	f.Gmail = gmail.New(h.gmail.Client(), h.gmail.BaseURL(), &rejectedTokens{})
	_ = google
	for i := 0; i < 3*DefaultMaxAttempts; i++ {
		if err := f.Poll(context.Background()); err == nil {
			t.Fatal("poll succeeded with a rejected token")
		}
	}
	if _, ok, _ := h.store.Skipped(context.Background(), "u1"); ok {
		t.Fatal("a message was skipped on a 401")
	}
}

type rejectedTokens struct{}

func (rejectedTokens) AccessToken(context.Context) (string, error) { return "rejected", nil }

// While signed out the feed waits on the session and polls as soon as a
// sign-in stores a token, not at the next interval.
func TestFeedWakesOnSignIn(t *testing.T) {
	h := newHarness(t)
	google := authtest.New(t)
	google.Access = gmailtest.AccessToken
	key := make([]byte, 32)
	rand.Read(key)
	store, err := auth.NewStore(filepath.Join(t.TempDir(), "google-token.json"), key, authtest.Account)
	if err != nil {
		t.Fatal(err)
	}
	session := auth.NewSession(google.Client(), store, slog.New(slog.DiscardHandler), time.Now)
	f := h.feed()
	f.Gmail = gmail.New(h.gmail.Client(), h.gmail.BaseURL(), session)
	f.WaitSignIn = session.Wait
	f.Interval = time.Hour

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() { f.Run(ctx); close(done) }()
	time.Sleep(50 * time.Millisecond) // let it poll once and wait
	if err := session.SignIn(ctx, "server-code-1"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for h.storedHistoryID() == "" {
		if time.Now().After(deadline) {
			t.Fatal("the feed did not poll after the sign-in, with a one-hour interval")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-done
}
