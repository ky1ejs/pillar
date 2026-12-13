package server

import (
	"context"
	"log/slog"
	"net/http"
	"net/mail"
	"regexp"
	"strings"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Pushes is what the device and notified-list endpoints need from the store.
type Pushes interface {
	PutDevice(ctx context.Context, d store.Device, t time.Time) error
	DeleteDevice(ctx context.Context, id string) error
	NotifiedSince(ctx context.Context, t time.Time) ([]store.Notified, error)
}

// Muter mutes a sender's address: rules.Rules.
type Muter interface {
	MuteSender(ctx context.Context, from string) error
}

// WithPushes serves the device, mute and notified-list endpoints. Without it
// they answer 503 not_configured.
func WithPushes(p Pushes, m Muter, log *slog.Logger) Option {
	return func(o *options) { o.pushes, o.muter, o.pushLog = p, m, log }
}

const (
	// maxPushBody bounds the bodies of PUT /v1/devices/{id} and POST
	// /v1/mute: a token is at most 200 hex digits, an address 320 bytes.
	maxPushBody = 4 << 10
	// maxSenderLen bounds a sender to mute: an address and a display name.
	maxSenderLen = 512
	// notifiedWindow is how far back GET /v1/notified reaches.
	notifiedWindow = 7 * 24 * time.Hour
)

// deviceIDRe matches the app's id for its install, such as a UUID.
var deviceIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// pushHandlers serves the device, mute and notified-list operations of
// ServerInterface.
type pushHandlers struct {
	pushes Pushes
	muter  Muter
	log    *slog.Logger
	now    func() time.Time
}

func newPushHandlers(o options, now func() time.Time) pushHandlers {
	log := o.pushLog
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return pushHandlers{pushes: o.pushes, muter: o.muter, log: log, now: now}
}

// pushReady answers 503 when the endpoints aren't configured.
func (h pushHandlers) pushReady(w http.ResponseWriter) bool {
	if h.pushes == nil || h.muter == nil {
		writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
		return false
	}
	return true
}

func (h pushHandlers) pushStoreFailed(w http.ResponseWriter, what string, err error) {
	h.log.Warn(what+" failed", "error", err)
	writeJSON(w, http.StatusInternalServerError, AuthError{"store_error"})
}

// validDeviceID answers 400 bad_device_id to an id that isn't one.
func validDeviceID(w http.ResponseWriter, id string) bool {
	if !deviceIDRe.MatchString(id) {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_device_id"})
		return false
	}
	return true
}

// PutDevice serves PUT /v1/devices/{id}.
func (h pushHandlers) PutDevice(w http.ResponseWriter, r *http.Request, id string) {
	if !h.pushReady(w) || !validDeviceID(w, id) {
		return
	}
	var body PutDeviceJSONRequestBody
	if !readJSON(w, r, maxPushBody, &body) {
		return
	}
	token := strings.ToLower(body.Token)
	if !apns.ValidToken(token) {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_token"})
		return
	}
	env := apns.Env(body.Environment)
	if env != apns.Sandbox && env != apns.Production {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_environment"})
		return
	}
	if err := h.pushes.PutDevice(r.Context(), store.Device{ID: id, Token: token, Env: string(env)}, h.now()); err != nil {
		h.pushStoreFailed(w, "device registration", err)
		return
	}
	h.log.Info("device registered", "device", apns.TokenHash(token), "environment", string(env))
	w.WriteHeader(http.StatusNoContent)
}

// DeleteDevice serves DELETE /v1/devices/{id}.
func (h pushHandlers) DeleteDevice(w http.ResponseWriter, r *http.Request, id string) {
	if !h.pushReady(w) || !validDeviceID(w, id) {
		return
	}
	if err := h.pushes.DeleteDevice(r.Context(), id); err != nil {
		h.pushStoreFailed(w, "device removal", err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// PostMute serves POST /v1/mute.
func (h pushHandlers) PostMute(w http.ResponseWriter, r *http.Request) {
	if !h.pushReady(w) {
		return
	}
	var body PostMuteJSONRequestBody
	if !readJSON(w, r, maxPushBody, &body) {
		return
	}
	addr, err := mail.ParseAddress(body.Sender)
	if len(body.Sender) > maxSenderLen || err != nil {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_sender"})
		return
	}
	if err := h.muter.MuteSender(r.Context(), addr.Address); err != nil {
		h.pushStoreFailed(w, "mute", err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// GetNotified serves GET /v1/notified.
func (h pushHandlers) GetNotified(w http.ResponseWriter, r *http.Request, params GetNotifiedParams) {
	if !h.pushReady(w) {
		return
	}
	// A week back at most: older records are pruned anyway.
	since := h.now().UTC().Add(-notifiedWindow).Truncate(time.Second)
	if params.Since != nil && *params.Since != "" {
		s, err := time.Parse(time.RFC3339, *params.Since)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_since"})
			return
		}
		if s.After(since) {
			since = s.UTC()
		}
	}
	list, err := h.pushes.NotifiedSince(r.Context(), since)
	if err != nil {
		h.pushStoreFailed(w, "notified list", err)
		return
	}
	out := NotifiedList{Since: since, Notified: []NotifiedEntry{}}
	for _, n := range list {
		out.Notified = append(out.Notified, NotifiedEntry{MessageID: n.MessageID, Level: n.Level, Reason: n.Reason, At: n.At.UTC()})
	}
	writeJSON(w, http.StatusOK, out)
}
