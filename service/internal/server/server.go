// Package server holds the service's HTTP handlers. api/openapi.yaml defines
// the endpoints the app calls, and scripts/generate-api generates their types
// (models.gen.go) and routes (server.gen.go) from it; docs/service.md explains
// every endpoint. Change the document first, then the handlers.
package server

import (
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
	HandlerFromMux(newHandlers(version, started, now, o), mux)
	registerPush(mux, o, now)
	registerSnooze(mux, o)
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
}

var _ ServerInterface = handlers{}

func newHandlers(version string, started time.Time, now func() time.Time, o options) handlers {
	return handlers{version: version, started: started, now: now, authHandlers: newAuthHandlers(o)}
}

// GetHealth serves GET /healthz.
func (h handlers) GetHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, Health{
		Status:        "ok",
		Version:       h.version,
		UptimeSeconds: int64(h.now().Sub(h.started) / time.Second),
	})
}
