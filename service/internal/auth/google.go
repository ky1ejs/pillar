package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
)

// Google's endpoints. Each host is on the egress allow list.
const (
	GoogleTokenURL    = "https://oauth2.googleapis.com/token"
	GoogleRevokeURL   = "https://oauth2.googleapis.com/revoke"
	GoogleUserinfoURL = "https://openidconnect.googleapis.com/v1/userinfo"
)

// errInvalidGrant is Google's invalid_grant: a code that is used, expired or
// for another client, or a refresh token that is revoked or expired.
var errInvalidGrant = errors.New("google answered invalid_grant")

// maxGoogleBody bounds how much of any Google response is read.
const maxGoogleBody = 64 << 10

type googleToken struct {
	AccessToken  string `json:"access_token"`
	ExpiresIn    int    `json:"expires_in"`
	RefreshToken string `json:"refresh_token"`
	Scope        string `json:"scope"`
	Error        string `json:"error"`
}

// Google talks to Google's OAuth endpoints as the web client. Its HTTP client
// must come from egress.NewClient outside tests.
type Google struct {
	ClientID     string
	ClientSecret string
	HTTP         *http.Client
	// The endpoints, which tests point at a fake.
	TokenURL    string
	RevokeURL   string
	UserinfoURL string
}

// NewGoogle returns a client for Google's real endpoints.
func NewGoogle(clientID, clientSecret string, client *http.Client) *Google {
	return &Google{
		ClientID: clientID, ClientSecret: clientSecret, HTTP: client,
		TokenURL: GoogleTokenURL, RevokeURL: GoogleRevokeURL, UserinfoURL: GoogleUserinfoURL,
	}
}

func (g *Google) postForm(ctx context.Context, u string, form url.Values) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, u, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	return g.HTTP.Do(req)
}

// token posts one grant to the token endpoint. Errors carry the status and
// Google's error code only, never the request or response body, which hold
// codes and tokens.
func (g *Google) token(ctx context.Context, form url.Values) (*googleToken, error) {
	form.Set("client_id", g.ClientID)
	form.Set("client_secret", g.ClientSecret)
	resp, err := g.postForm(ctx, g.TokenURL, form)
	if err != nil {
		return nil, redactURLError(err)
	}
	defer resp.Body.Close()
	var t googleToken
	_ = json.NewDecoder(io.LimitReader(resp.Body, maxGoogleBody)).Decode(&t)
	if t.Error == "invalid_grant" {
		return nil, errInvalidGrant
	}
	if resp.StatusCode != http.StatusOK || t.AccessToken == "" {
		return nil, fmt.Errorf("google token endpoint: status %d %s", resp.StatusCode, safeErrorCode(t.Error))
	}
	return &t, nil
}

// exchangeRedirectURI is the redirect_uri sent with a server auth code from
// Google Sign-In on iOS. The code was issued to the app, not through a web
// redirect, and Google's guide to server-side access says to send an empty
// redirect URI for a code with no web redirect behind it. This is an
// assumption to check against a real sign-in (docs/service.md).
const exchangeRedirectURI = ""

// exchange swaps a one-time server auth code for tokens.
func (g *Google) exchange(ctx context.Context, code string) (*googleToken, error) {
	return g.token(ctx, url.Values{
		"grant_type":   {"authorization_code"},
		"code":         {code},
		"redirect_uri": {exchangeRedirectURI},
	})
}

func (g *Google) refresh(ctx context.Context, refreshToken string) (*googleToken, error) {
	return g.token(ctx, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {refreshToken}})
}

// email reports which account an access token belongs to, and whether Google
// has verified that address.
func (g *Google) email(ctx context.Context, accessToken string) (string, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, g.UserinfoURL, nil)
	if err != nil {
		return "", false, err
	}
	req.Header.Set("Authorization", "Bearer "+accessToken)
	resp, err := g.HTTP.Do(req)
	if err != nil {
		return "", false, redactURLError(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", false, fmt.Errorf("google userinfo: status %d", resp.StatusCode)
	}
	var body struct {
		Email         string `json:"email"`
		EmailVerified bool   `json:"email_verified"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, maxGoogleBody)).Decode(&body); err != nil {
		return "", false, errors.New("google userinfo: unreadable body")
	}
	return normalizeAccount(body.Email), body.EmailVerified, nil
}

// revoke asks Google to drop the grant a token belongs to.
func (g *Google) revoke(ctx context.Context, token string) error {
	resp, err := g.postForm(ctx, g.RevokeURL, url.Values{"token": {token}})
	if err != nil {
		return redactURLError(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("google revoke: status %d", resp.StatusCode)
	}
	return nil
}

// redactURLError keeps a transport error's cause but drops the URL and
// method that *url.Error adds. None of the URLs here carry a secret today;
// this keeps it that way if one ever gains a query.
func redactURLError(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) {
		return fmt.Errorf("google request failed: %w", ue.Err)
	}
	return err
}

// safeErrorCode passes Google's OAuth error codes, which are short snake_case
// words, and drops anything else.
func safeErrorCode(s string) string {
	if len(s) > 40 {
		return ""
	}
	for _, r := range s {
		if !(r == '_' || r >= 'a' && r <= 'z') {
			return ""
		}
	}
	return s
}
