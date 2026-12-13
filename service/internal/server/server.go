// Package server holds the service's HTTP handlers. api/openapi.yaml defines
// the endpoints the app calls, and scripts/generate-api generates their types
// (models.gen.go) and routes (server.gen.go) from it; docs/service.md explains
// every endpoint. Change the document first, then the handlers.
package server

import (
	"errors"
	"net/http"
	"time"
)

// New returns the service's routes. version is the build's version string;
// started is when the process started; now is time.Now outside tests.
func New(version string, started time.Time, now func() time.Time, opts ...Option) http.Handler {
	var o options
	for _, opt := range opts {
		opt(&o)
	}
	mux := http.NewServeMux()
	h := newHandlers(version, started, now, o)
	HandlerWithOptions(h, StdHTTPServerOptions{BaseRouter: mux, ErrorHandlerFunc: h.paramError})
	registerReports(mux, o)
	return mux
}

// handlers serves the operations of ServerInterface, the routes generated
// from api/openapi.yaml.
type handlers struct {
	version string
	started time.Time
	now     func() time.Time
	authHandlers
	pushHandlers
	snoozeHandlers
}

var _ ServerInterface = handlers{}

func newHandlers(version string, started time.Time, now func() time.Time, o options) handlers {
	return handlers{
		version:        version,
		started:        started,
		now:            now,
		authHandlers:   newAuthHandlers(o),
		pushHandlers:   newPushHandlers(o, now),
		snoozeHandlers: newSnoozeHandlers(o),
	}
}

// paramError answers a request whose path or query parameter the generated
// routes couldn't bind, as the hand-written routes did before them. Path
// parameters are strings, which bind whenever the route matches; should one
// fail, it gets the handler's refusal of a bad value (503 not_configured
// first when the endpoint isn't wired, then 400 with the parameter's reason).
// The one case that does get here is a since given more than once, which the
// generated code refuses: GET /v1/notified has always read the first.
func (h handlers) paramError(w http.ResponseWriter, r *http.Request, err error) {
	var bad *InvalidParamFormatError
	if !errors.As(err, &bad) {
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_request"})
		return
	}
	switch bad.ParamName {
	case "id":
		if h.pushReady(w) {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_device_id"})
		}
	case "since":
		since := r.URL.Query().Get("since")
		h.GetNotified(w, r, GetNotifiedParams{Since: &since})
	case "threadId":
		if h.snoozeReady(w) {
			writeJSON(w, http.StatusBadRequest, AuthError{"bad_thread_id"})
		}
	default:
		writeJSON(w, http.StatusBadRequest, AuthError{"bad_request"})
	}
}

// GetHealth serves GET /healthz.
func (h handlers) GetHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, Health{
		Status:        "ok",
		Version:       h.version,
		UptimeSeconds: int64(h.now().Sub(h.started) / time.Second),
	})
}
