package feed

import (
	"context"
	"crypto/rand"
	"errors"
	"log/slog"
	"path/filepath"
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
