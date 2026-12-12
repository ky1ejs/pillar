// Package server holds the service's HTTP handlers. docs/service.md lists
// every endpoint; document new ones there.
package server

import (
	"encoding/json"
	"net/http"
	"time"
)

// Health is the body of GET /healthz.
type Health struct {
	Status        string `json:"status"`
	Version       string `json:"version"`
	UptimeSeconds int64  `json:"uptime_seconds"`
}

// New returns the service's routes. version is the build's version string;
// started is when the process started; now is time.Now outside tests.
func New(version string, started time.Time, now func() time.Time, opts ...Option) http.Handler {
	var o options
	for _, opt := range opts {
		opt(&o)
	}
	mux := http.NewServeMux()
	registerAuth(mux, o)
	registerPush(mux, o, now)
	registerSnooze(mux, o)
	registerReports(mux, o)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		json.NewEncoder(w).Encode(Health{
			Status:        "ok",
			Version:       version,
			UptimeSeconds: int64(now().Sub(started) / time.Second),
		})
	})
	return mux
}
