// Package authtest is a fake of Google's token, userinfo and revoke
// endpoints, for tests. It holds no real client ID, secret, token or
// address: every value is made up.
package authtest

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/ky1ejs/pillar/service/internal/auth"
)

// Made-up credentials the fake expects.
const (
	ClientID     = "test-web-client.apps.example.com"
	ClientSecret = "test-client-secret-not-real"
	Account      = "reader@example.com"
)

// DefaultScope is what sign-in should get back: gmail.modify and the
// identity scopes, as Google writes them.
const DefaultScope = "openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile https://www.googleapis.com/auth/gmail.modify"

// Google is a fake Google. Set its fields before a request to change what it
// answers; read its records after.
type Google struct {
	*httptest.Server

	mu sync.Mutex
	// What the token endpoint grants.
	Scope     string
	Refresh   string // the refresh token an exchange returns; "" for none
	ExpiresIn int
	// ExchangeError and RefreshError, if set, are the OAuth error code
	// (such as invalid_grant) the token endpoint answers with.
	ExchangeError string
	RefreshError  string
	// Access, if set, is the access token every grant hands out, so a fake
	// Gmail that accepts one fixed token can take it.
	Access string
	// What userinfo reports.
	Email    string
	Verified bool

	// Records.
	TokenForms []url.Values
	Userinfo   int
	Revoked    []string
	issued     int
	// Issued holds every access token handed out, so tests can look for them
	// in logs.
	Issued []string
}

// New starts a fake Google, closed when the test ends.
func New(t *testing.T) *Google {
	t.Helper()
	g := &Google{Scope: DefaultScope, Refresh: "refresh-token-fake-1", ExpiresIn: 3600, Email: Account, Verified: true}
	g.Server = httptest.NewServer(http.HandlerFunc(g.serve))
	t.Cleanup(g.Close)
	return g
}

func (g *Google) serve(w http.ResponseWriter, r *http.Request) {
	g.mu.Lock()
	defer g.mu.Unlock()
	switch r.URL.Path {
	case "/token":
		_ = r.ParseForm()
		g.TokenForms = append(g.TokenForms, r.PostForm)
		if r.PostForm.Get("client_id") != ClientID || r.PostForm.Get("client_secret") != ClientSecret {
			w.WriteHeader(http.StatusUnauthorized)
			json.NewEncoder(w).Encode(map[string]string{"error": "invalid_client"})
			return
		}
		body := map[string]any{"expires_in": g.ExpiresIn, "token_type": "Bearer", "scope": g.Scope}
		switch r.PostForm.Get("grant_type") {
		case "authorization_code":
			if g.ExchangeError != "" {
				w.WriteHeader(http.StatusBadRequest)
				json.NewEncoder(w).Encode(map[string]string{"error": g.ExchangeError, "error_description": "Bad Request"})
				return
			}
			if g.Refresh != "" {
				body["refresh_token"] = g.Refresh
			}
		case "refresh_token":
			if g.RefreshError != "" {
				w.WriteHeader(http.StatusBadRequest)
				json.NewEncoder(w).Encode(map[string]string{"error": g.RefreshError, "error_description": "Token has been expired or revoked."})
				return
			}
		default:
			w.WriteHeader(http.StatusBadRequest)
			json.NewEncoder(w).Encode(map[string]string{"error": "unsupported_grant_type"})
			return
		}
		g.issued++
		access := fmt.Sprintf("access-token-fake-%d", g.issued)
		if g.Access != "" {
			access = g.Access
		}
		g.Issued = append(g.Issued, access)
		body["access_token"] = access
		json.NewEncoder(w).Encode(body)
	case "/userinfo":
		g.Userinfo++
		if !slices.Contains(g.Issued, strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")) {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"email": g.Email, "email_verified": g.Verified})
	case "/revoke":
		_ = r.ParseForm()
		g.Revoked = append(g.Revoked, r.PostForm.Get("token"))
	default:
		http.NotFound(w, r)
	}
}

// Lock and Unlock guard the fields while a test changes or reads them.
func (g *Google) Lock()   { g.mu.Lock() }
func (g *Google) Unlock() { g.mu.Unlock() }

// Client returns an auth.Google pointed at this fake.
func (g *Google) Client() *auth.Google {
	c := auth.NewGoogle(ClientID, ClientSecret, g.Server.Client())
	c.TokenURL, c.RevokeURL, c.UserinfoURL = g.URL+"/token", g.URL+"/revoke", g.URL+"/userinfo"
	return c
}

// Calls returns how many token requests of a grant type were made.
func (g *Google) Calls(grantType string) int {
	g.mu.Lock()
	defer g.mu.Unlock()
	n := 0
	for _, f := range g.TokenForms {
		if f.Get("grant_type") == grantType {
			n++
		}
	}
	return n
}
