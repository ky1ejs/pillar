package server

import (
	"context"
	"log/slog"
	"net/http"
	"time"

	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Snoozes is what the snooze endpoints need: snooze.Scheduler.
type Snoozes interface {
	Snooze(ctx context.Context, threadID string, at time.Time) error
	Cancel(ctx context.Context, threadID string) error
	List(ctx context.Context) ([]store.Snooze, error)
}

// WithSnoozes serves the snooze endpoints. Without it they answer 503
// not_configured.
func WithSnoozes(s Snoozes, log *slog.Logger) Option {
	return func(o *options) { o.snoozes, o.snoozeLog = s, log }
}

// maxSnoozeBody bounds the body of PUT /v1/snoozes/{threadId}: one time.
const maxSnoozeBody = 1 << 10

// SnoozeEntry is one snooze in GET /v1/snoozes.
type SnoozeEntry struct {
	ThreadID string    `json:"thread_id"`
	ReturnAt time.Time `json:"return_at"`
}

// SnoozeList is the body of GET /v1/snoozes.
type SnoozeList struct {
	Snoozes []SnoozeEntry `json:"snoozes"`
}

func registerSnooze(mux *http.ServeMux, o options) {
	log := o.snoozeLog
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	ready := func(w http.ResponseWriter) bool {
		if o.snoozes == nil {
			writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
			return false
		}
		return true
	}
	threadID := func(w http.ResponseWriter, r *http.Request) (string, bool) {
		id := r.PathValue("threadId")
		if !gmail.ValidID(id) {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_thread_id"})
			return "", false
		}
		return id, true
	}
	storeFailed := func(w http.ResponseWriter, what string, err error) {
		log.Warn(what+" failed", "error", err)
		writeJSON(w, http.StatusInternalServerError, AuthError{"store_error"})
	}

	mux.HandleFunc("PUT /v1/snoozes/{threadId}", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		id, ok := threadID(w, r)
		if !ok {
			return
		}
		var body struct {
			ReturnAt string `json:"return_at"`
		}
		if !readJSON(w, r, maxSnoozeBody, &body) {
			return
		}
		at, err := time.Parse(time.RFC3339, body.ReturnAt)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_return_at"})
			return
		}
		if err := o.snoozes.Snooze(r.Context(), id, at.Truncate(time.Second)); err != nil {
			storeFailed(w, "snooze", err)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("DELETE /v1/snoozes/{threadId}", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		id, ok := threadID(w, r)
		if !ok {
			return
		}
		if err := o.snoozes.Cancel(r.Context(), id); err != nil {
			storeFailed(w, "snooze cancel", err)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("GET /v1/snoozes", func(w http.ResponseWriter, r *http.Request) {
		if !ready(w) {
			return
		}
		list, err := o.snoozes.List(r.Context())
		if err != nil {
			storeFailed(w, "snooze list", err)
			return
		}
		out := SnoozeList{Snoozes: []SnoozeEntry{}}
		for _, z := range list {
			out.Snoozes = append(out.Snoozes, SnoozeEntry{z.ThreadID, z.ReturnAt.UTC()})
		}
		writeJSON(w, http.StatusOK, out)
	})
}
