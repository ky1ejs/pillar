package server

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"mime"
	"net/http"

	"github.com/ky1ejs/pillar/service/internal/auth"
)

// Auth is what the sign-in endpoints need from auth.Session.
type Auth interface {
	SignIn(ctx context.Context, code string) error
	SignedIn() bool
}

// Option configures New.
type Option func(*options)

type options struct {
	auth Auth
	log  *slog.Logger

	pushes  Pushes
	muter   Muter
	pushLog *slog.Logger

	snoozes   Snoozes
	snoozeLog *slog.Logger

	reports     ReportIntake
	reportStore ReportStore
	reportsDir  string
	reportsLog  *slog.Logger
}

// WithAuth serves the sign-in endpoints from a. Without it they answer as
// not configured.
func WithAuth(a Auth, log *slog.Logger) Option {
	return func(o *options) { o.auth, o.log = a, log }
}

const (
	// maxCodeBody bounds POST /v1/auth/code's body. A Google server auth code
	// is under a hundred characters.
	maxCodeBody = 4 << 10
	// maxCodeLen bounds the code itself.
	maxCodeLen = 1024
)

// AuthError is the body of a refused request, to any endpoint: Error, the
// schema api/openapi.yaml names.
type AuthError = Error

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

// authHandlers serves the sign-in operations of ServerInterface.
type authHandlers struct {
	auth Auth
	log  *slog.Logger
}

func newAuthHandlers(o options) authHandlers {
	log := o.log
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return authHandlers{auth: o.auth, log: log}
}

// GetAuthStatus serves GET /v1/auth/status.
func (h authHandlers) GetAuthStatus(w http.ResponseWriter, r *http.Request) {
	if h.auth == nil {
		writeJSON(w, http.StatusOK, AuthStatus{})
		return
	}
	writeJSON(w, http.StatusOK, AuthStatus{Configured: true, SignedIn: h.auth.SignedIn()})
}

// PostAuthCode serves POST /v1/auth/code.
func (h authHandlers) PostAuthCode(w http.ResponseWriter, r *http.Request) {
	if h.auth == nil {
		writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
		return
	}
	var body PostAuthCodeJSONRequestBody
	if !readJSON(w, r, maxCodeBody, &body) {
		return
	}
	if body.Code == "" || len(body.Code) > maxCodeLen || !printableASCII(body.Code) {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_code"})
		return
	}

	switch err := h.auth.SignIn(r.Context(), body.Code); {
	case err == nil:
		writeJSON(w, http.StatusOK, AuthStatus{Configured: true, SignedIn: true})
	case errors.Is(err, auth.ErrCodeReplayed):
		writeJSON(w, http.StatusConflict, AuthError{"code_already_used"})
	case errors.Is(err, auth.ErrTooManyCodes):
		writeJSON(w, http.StatusTooManyRequests, AuthError{"too_many_attempts"})
	case errors.Is(err, auth.ErrCodeRejected):
		writeJSON(w, http.StatusBadRequest, AuthError{"code_rejected"})
	case errors.Is(err, auth.ErrScopeRefused):
		writeJSON(w, http.StatusForbidden, AuthError{"scope_refused"})
	case errors.Is(err, auth.ErrAccountRefused):
		writeJSON(w, http.StatusForbidden, AuthError{"account_refused"})
	case errors.Is(err, auth.ErrNoRefreshToken):
		writeJSON(w, http.StatusBadGateway, AuthError{"no_refresh_token"})
	default:
		// The session logged the cause; its errors carry no secrets.
		h.log.Warn("sign-in failed", "error", err)
		writeJSON(w, http.StatusBadGateway, AuthError{"sign_in_failed"})
	}
}

// readJSON decodes a request body that must be exactly one JSON object of at
// most limit bytes, with no fields v lacks. On failure it answers the request
// itself (415 json_required, 413 body_too_large or 400 bad_request) and
// returns false.
func readJSON(w http.ResponseWriter, r *http.Request, limit int64, v any) bool {
	// JSON only: a browser can't send it cross-site without a CORS
	// preflight, which this service never answers.
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "application/json" {
		writeJSON(w, http.StatusUnsupportedMediaType, AuthError{"json_required"})
		return false
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
	dec.DisallowUnknownFields()
	err := dec.Decode(v)
	if err == nil {
		if err = dec.Decode(&struct{}{}); err == io.EOF {
			err = nil
		} else if err == nil {
			err = errors.New("trailing data")
		}
	}
	if err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			writeJSON(w, http.StatusRequestEntityTooLarge, AuthError{"body_too_large"})
		} else {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_request"})
		}
		return false
	}
	return true
}

func printableASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x21 || s[i] > 0x7e {
			return false
		}
	}
	return true
}
