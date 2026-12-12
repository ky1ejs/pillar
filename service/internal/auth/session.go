package auth

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/ky1ejs/pillar/service/internal/token"
)

// Errors SignIn and AccessToken return. Callers tell them apart with
// errors.Is; none of their messages holds a code, a token or an address.
var (
	// ErrSignedOut is token.ErrSignedOut, the service's one "signed out":
	// nobody has signed in, or Google refused the stored refresh token.
	ErrSignedOut = token.ErrSignedOut
	// ErrCodeReplayed means this server code was already presented. Google
	// codes are single use, so the service never sends one twice.
	ErrCodeReplayed = errors.New("this sign-in code was already used")
	// ErrTooManyCodes means too many codes arrived within CodeMemory.
	ErrTooManyCodes = errors.New("too many sign-in attempts; try again later")
	// ErrCodeRejected means Google refused the code: expired, used, or
	// issued for another client.
	ErrCodeRejected = errors.New("google refused the sign-in code")
	// ErrScopeRefused means Google granted scopes other than gmail.modify
	// and the identity scopes, or no gmail.modify at all (NFR-11).
	ErrScopeRefused = errors.New("the grant's scopes are not gmail.modify and sign-in's identity scopes")
	// ErrAccountRefused means the code is for an account other than the
	// allowed one, or one whose address Google has not verified.
	ErrAccountRefused = errors.New("the code is for an account this service does not accept")
	// ErrNoRefreshToken means Google returned no refresh token.
	ErrNoRefreshToken = errors.New("google returned no refresh token")
)

// Scopes.
const (
	// GmailModifyScope is the one Gmail scope the service holds (NFR-11).
	GmailModifyScope = "https://www.googleapis.com/auth/gmail.modify"
)

// identityScopes are what Google Sign-In asks for to identify the user, in
// both the short form the app sends and the URL form Google may write back.
var identityScopes = map[string]bool{
	"openid":  true,
	"email":   true,
	"profile": true,
	"https://www.googleapis.com/auth/userinfo.email":   true,
	"https://www.googleapis.com/auth/userinfo.profile": true,
}

// checkScopes refuses a grant that lacks gmail.modify or holds anything other
// than gmail.modify and the identity scopes. That shuts out
// https://mail.google.com/, every gmail.settings.* scope, and anything else
// Google might add from an earlier grant (include_granted_scopes).
func checkScopes(granted string) (bad string, ok bool) {
	hasModify := false
	for _, s := range strings.Fields(granted) {
		switch {
		case s == GmailModifyScope:
			hasModify = true
		case identityScopes[s]:
		default:
			return s, false
		}
	}
	if !hasModify {
		return GmailModifyScope + " missing", false
	}
	return "", true
}

const (
	// CodeMemory is how long a presented code is remembered, to refuse a
	// replay without asking Google. Google's codes expire within minutes.
	CodeMemory = time.Hour
	// MaxCodes bounds the codes remembered within CodeMemory. Sign-in is
	// rare; more than this many attempts in an hour is a client in a loop.
	MaxCodes = 64
	// refreshMargin is how long before expiry an access token is replaced.
	refreshMargin = 2 * time.Minute
)

// Session is a token.Source.
var (
	_ token.Source      = (*Session)(nil)
	_ token.Invalidator = (*Session)(nil)
	_ token.Refuser     = (*Session)(nil)
)

// Session is the service's Google sign-in: it turns the app's server code
// into a sealed refresh token, and is the token source the Gmail client asks
// for access tokens.
type Session struct {
	google *Google
	store  *Store
	log    *slog.Logger
	now    func() time.Time

	// signIn serialises sign-ins and guards seen.
	signIn sync.Mutex
	seen   map[[sha256.Size]byte]time.Time

	// refresh serialises refreshes, so only one reaches Google at a time.
	// It is held across the network; mu never is.
	refresh sync.Mutex

	mu     sync.Mutex
	access string
	expiry time.Time
	// dead is the refresh token Google last answered invalid_grant for. It
	// isn't sent again until a sign-in stores another, so while signed out
	// the service makes no requests to Google at all.
	dead string
	// changed is closed, and replaced, each time a sign-in stores a token.
	changed chan struct{}
	// gen counts sign-ins, so a refresh that started before one doesn't
	// overwrite what it stored.
	gen int
}

// NewSession returns a session over a store and Google's endpoints. now is
// time.Now outside tests.
func NewSession(google *Google, store *Store, log *slog.Logger, now func() time.Time) *Session {
	return &Session{
		google: google, store: store, log: log, now: now,
		seen:    map[[sha256.Size]byte]time.Time{},
		changed: make(chan struct{}),
	}
}

// remember records a code, refusing one already seen within CodeMemory or
// one over MaxCodes. The caller holds s.signIn.
func (s *Session) remember(code string) error {
	now := s.now()
	for h, at := range s.seen {
		if now.Sub(at) > CodeMemory {
			delete(s.seen, h)
		}
	}
	h := sha256.Sum256([]byte(code))
	if _, ok := s.seen[h]; ok {
		return ErrCodeReplayed
	}
	if len(s.seen) >= MaxCodes {
		return ErrTooManyCodes
	}
	s.seen[h] = now
	return nil
}

// SignIn exchanges a one-time server auth code from Google Sign-In for a
// refresh token and stores it sealed. It stores nothing unless the grant's
// scopes pass checkScopes and the account is verified and, when one is
// configured, the allowed account. A refused grant is revoked, since Google
// has issued it and a grant nobody holds is still a way into the mailbox.
func (s *Session) SignIn(ctx context.Context, code string) error {
	s.signIn.Lock()
	defer s.signIn.Unlock()
	if err := s.remember(code); err != nil {
		return err
	}
	// Once the code is spent, finish even if the caller goes away: a
	// half-done sign-in would leave a grant issued and nobody holding it.
	ctx = context.WithoutCancel(ctx)

	t, err := s.google.exchange(ctx, code)
	if errors.Is(err, errInvalidGrant) {
		s.log.Warn("sign-in refused", "reason", "code rejected by google")
		return ErrCodeRejected
	}
	if err != nil {
		s.log.Warn("sign-in failed", "reason", "exchange", "error", err)
		return fmt.Errorf("exchanging the sign-in code: %w", err)
	}

	refuse := func(reason string, err error) error {
		revokeErr := s.google.revoke(ctx, firstNonEmpty(t.RefreshToken, t.AccessToken))
		s.log.Warn("sign-in refused", "reason", reason, "grant_revoked", revokeErr == nil)
		if revokeErr != nil {
			s.log.Error("revoking a refused grant failed: remove the app's access in the Google account's security settings", "error", revokeErr)
		}
		return err
	}
	// A transient failure isn't a verdict on the grant. Revoking it would
	// also end the grant behind a working stored token for this account, so
	// it is revoked only when nothing usable is stored.
	fail := func(reason string, err error) error {
		if s.SignedIn() {
			s.log.Warn("sign-in failed; the stored token is kept", "reason", reason, "error", err)
			return err
		}
		return refuse(reason, err)
	}

	if bad, ok := checkScopes(t.Scope); !ok {
		// A scope name is not a secret, and the log is how Kyle learns
		// which box to untick.
		return refuse("scope "+bad, ErrScopeRefused)
	}
	email, verified, err := s.google.email(ctx, t.AccessToken)
	if err != nil {
		return fail("account check failed", fmt.Errorf("checking which account signed in: %w", err))
	}
	if email == "" || !verified || (s.store.allowed != "" && email != s.store.allowed) {
		return refuse("account not allowed", ErrAccountRefused)
	}
	if t.RefreshToken == "" {
		// Not revoked: revoking would also end the grant behind any token
		// already stored for this account.
		s.log.Warn("sign-in refused", "reason", "no refresh token")
		return ErrNoRefreshToken
	}
	if err := s.store.Save(email, t.RefreshToken, t.Scope); err != nil {
		return fail("saving the token failed", fmt.Errorf("saving the token: %w", err))
	}

	s.mu.Lock()
	s.access, s.expiry, s.dead = t.AccessToken, s.now().Add(time.Duration(t.ExpiresIn)*time.Second), ""
	s.gen++
	close(s.changed)
	s.changed = make(chan struct{})
	s.mu.Unlock()
	s.log.Info("signed in", "scope", t.Scope)
	return nil
}

// AccessToken returns an access token for the Gmail API, refreshing it when
// it is within a couple of minutes of expiry. It returns an error wrapping
// ErrSignedOut when no token is stored, the stored one can't be read with
// this key and account, or Google refused it. Any other error is transient.
func (s *Session) AccessToken(ctx context.Context) (string, error) {
	s.refresh.Lock()
	defer s.refresh.Unlock()
	s.mu.Lock()
	access, valid, gen := s.access, s.access != "" && s.expiry.Sub(s.now()) > refreshMargin, s.gen
	s.mu.Unlock()
	if valid {
		return access, nil
	}
	_, refresh, err := s.store.Load()
	if err != nil {
		return "", fmt.Errorf("%w: %w", ErrSignedOut, err)
	}
	s.mu.Lock()
	dead := refresh == s.dead
	s.mu.Unlock()
	if dead {
		return "", ErrSignedOut
	}
	t, err := s.google.refresh(ctx, refresh)
	s.mu.Lock()
	defer s.mu.Unlock()
	if errors.Is(err, errInvalidGrant) {
		// The file stays: invalid_grant can also come from a clock or
		// client mix-up, and the next sign-in overwrites it anyway. dead
		// names this token only, so a sign-in meanwhile isn't undone.
		s.dead = refresh
		s.log.Warn("google refused the stored token; signed out until the next sign-in")
		return "", ErrSignedOut
	}
	if err != nil {
		return "", err
	}
	if s.gen == gen {
		s.access, s.expiry = t.AccessToken, s.now().Add(time.Duration(t.ExpiresIn)*time.Second)
	}
	return t.AccessToken, nil
}

// Invalidate drops the cached access token, for when Gmail answers 401 to a
// token that hasn't reached its expiry.
func (s *Session) Invalidate() {
	s.mu.Lock()
	s.access = ""
	s.mu.Unlock()
}

// Refuse is for a 401 that a freshly refreshed access token did not cure: the
// grant is gone, though Google's token endpoint hasn't said so. It drops the
// access token and treats the stored refresh token as refused, as after
// invalid_grant, so the service is signed out until the next sign-in.
func (s *Session) Refuse() {
	_, refresh, err := s.store.Load()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.access = ""
	if err == nil {
		s.dead = refresh
	}
	s.log.Warn("gmail refused a fresh access token; signed out until the next sign-in")
}

// SignedIn reports whether a stored token is readable and Google hasn't
// refused it. It makes no request to Google and never waits on a refresh.
func (s *Session) SignedIn() bool {
	_, refresh, err := s.store.Load()
	s.mu.Lock()
	defer s.mu.Unlock()
	return err == nil && refresh != s.dead
}

// Wait blocks until the session is signed in or ctx ends. Work that needs
// Gmail (the change feed, the snooze scheduler) waits here after
// AccessToken returns ErrSignedOut, rather than retrying in a loop.
func (s *Session) Wait(ctx context.Context) error {
	for {
		s.mu.Lock()
		changed := s.changed
		s.mu.Unlock()
		if s.SignedIn() {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-changed:
		}
	}
}

func firstNonEmpty(s ...string) string {
	for _, v := range s {
		if v != "" {
			return v
		}
	}
	return ""
}
