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

// NotifiedEntry is one alert in GET /v1/notified: ids, a level, a reason
// code and a time. Never mail.
type NotifiedEntry struct {
	MessageID string    `json:"message_id"`
	Level     string    `json:"level"`
	Reason    string    `json:"reason"`
	At        time.Time `json:"at"`
}

// NotifiedList is the body of GET /v1/notified.
type NotifiedList struct {
	Since    time.Time       `json:"since"`
	Notified []NotifiedEntry `json:"notified"`
}

func registerPush(mux *http.ServeMux, o options, now func() time.Time) {
	log := o.pushLog
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	// ready answers 503 when the endpoints aren't configured.
	ready := func(w http.ResponseWriter) bool {
		if o.pushes == nil || o.muter == nil {
			writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
			return false
		}
		return true
	}
	storeFailed := func(w http.ResponseWriter, what string, err error) {
		log.Warn(what+" failed", "error", err)
		writeJSON(w, http.StatusInternalServerError, AuthError{"store_error"})
	}

	mux.HandleFunc("PUT /v1/devices/{id}", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		id := r.PathValue("id")
		if !deviceIDRe.MatchString(id) {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_device_id"})
			return
		}
		var body struct {
			Token       string `json:"token"`
			Environment string `json:"environment"`
		}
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
		if err := o.pushes.PutDevice(r.Context(), store.Device{ID: id, Token: token, Env: string(env)}, now()); err != nil {
			storeFailed(w, "device registration", err)
			return
		}
		log.Info("device registered", "device", apns.TokenHash(token), "environment", string(env))
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("DELETE /v1/devices/{id}", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		id := r.PathValue("id")
		if !deviceIDRe.MatchString(id) {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_device_id"})
			return
		}
		if err := o.pushes.DeleteDevice(r.Context(), id); err != nil {
			storeFailed(w, "device removal", err)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("POST /v1/mute", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		var body struct {
			Sender string `json:"sender"`
		}
		if !readJSON(w, r, maxPushBody, &body) {
			return
		}
		addr, err := mail.ParseAddress(body.Sender)
		if len(body.Sender) > maxSenderLen || err != nil {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_sender"})
			return
		}
		if err := o.muter.MuteSender(r.Context(), addr.Address); err != nil {
			storeFailed(w, "mute", err)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("GET /v1/notified", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		// A week back at most: older records are pruned anyway.
		since := now().UTC().Add(-notifiedWindow).Truncate(time.Second)
		if v := r.URL.Query().Get("since"); v != "" {
			s, err := time.Parse(time.RFC3339, v)
			if err != nil {
				writeJSON(w, http.StatusBadRequest, AuthError{"bad_since"})
				return
			}
			if s.After(since) {
				since = s.UTC()
			}
		}
		list, err := o.pushes.NotifiedSince(r.Context(), since)
		if err != nil {
			storeFailed(w, "notified list", err)
			return
		}
		out := NotifiedList{Since: since, Notified: []NotifiedEntry{}}
		for _, n := range list {
			out.Notified = append(out.Notified, NotifiedEntry{n.MessageID, n.Level, n.Reason, n.At.UTC()})
		}
		writeJSON(w, http.StatusOK, out)
	})
}
