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

// snoozeHandlers serves the snooze operations of ServerInterface.
type snoozeHandlers struct {
	snoozes Snoozes
	log     *slog.Logger
}

func newSnoozeHandlers(o options) snoozeHandlers {
	log := o.snoozeLog
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return snoozeHandlers{snoozes: o.snoozes, log: log}
}

// snoozeReady answers 503 when the endpoints aren't configured.
func (h snoozeHandlers) snoozeReady(w http.ResponseWriter) bool {
	if h.snoozes == nil {
		writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
		return false
	}
	return true
}

func (h snoozeHandlers) snoozeStoreFailed(w http.ResponseWriter, what string, err error) {
	h.log.Warn(what+" failed", "error", err)
	writeJSON(w, http.StatusInternalServerError, AuthError{"store_error"})
}

// validThreadID answers 400 bad_thread_id to an id that isn't a Gmail one.
func validThreadID(w http.ResponseWriter, id string) bool {
	if !gmail.ValidID(id) {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_thread_id"})
		return false
	}
	return true
}

// PutSnooze serves PUT /v1/snoozes/{threadId}.
func (h snoozeHandlers) PutSnooze(w http.ResponseWriter, r *http.Request, threadID string) {
	if !h.snoozeReady(w) || !validThreadID(w, threadID) {
		return
	}
	// ReturnAt is a string (x-go-type in the document) and parsed here, so a
	// time without an offset is refused as bad_return_at, not bad_request.
	var body PutSnoozeJSONRequestBody
	if !readJSON(w, r, maxSnoozeBody, &body) {
		return
	}
	at, err := time.Parse(time.RFC3339, body.ReturnAt)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_return_at"})
		return
	}
	if err := h.snoozes.Snooze(r.Context(), threadID, at.Truncate(time.Second)); err != nil {
		h.snoozeStoreFailed(w, "snooze", err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// DeleteSnooze serves DELETE /v1/snoozes/{threadId}.
func (h snoozeHandlers) DeleteSnooze(w http.ResponseWriter, r *http.Request, threadID string) {
	if !h.snoozeReady(w) || !validThreadID(w, threadID) {
		return
	}
	if err := h.snoozes.Cancel(r.Context(), threadID); err != nil {
		h.snoozeStoreFailed(w, "snooze cancel", err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// GetSnoozes serves GET /v1/snoozes.
func (h snoozeHandlers) GetSnoozes(w http.ResponseWriter, r *http.Request) {
	if !h.snoozeReady(w) {
		return
	}
	list, err := h.snoozes.List(r.Context())
	if err != nil {
		h.snoozeStoreFailed(w, "snooze list", err)
		return
	}
	cancelling := []string{}
	out := SnoozeList{Snoozes: []SnoozeEntry{}, CancellingThreadIds: &cancelling}
	for _, z := range list {
		switch z.State {
		case store.SnoozePending, store.SnoozeSnoozed:
			applied := z.State == store.SnoozeSnoozed
			out.Snoozes = append(out.Snoozes, SnoozeEntry{ThreadID: z.ThreadID, ReturnAt: z.ReturnAt.UTC(), Applied: &applied})
		case store.SnoozeCancelled:
			cancelling = append(cancelling, z.ThreadID)
		}
	}
	writeJSON(w, http.StatusOK, out)
}
