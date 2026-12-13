// Package egress is the service's only outbound network path.
//
// The service holds a Gmail token that can change your mail, and an APNs key.
// So every outbound request goes through a transport that refuses any host
// not named here, rather than trusting that no code path, ours or a
// dependency's, ever dials somewhere else. There is no telemetry to switch off
// because there is nowhere for it to go.
//
// Every outbound HTTP client in the service comes from NewClient. A test in
// this package fails if code elsewhere in the service builds its own client or
// transport, or uses net/http's default client.
//
// Changing this list needs Kyle's approval (FOUNDING.md, "Asks Kyle first").
// Document every change in docs/service.md.
package egress

import (
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
)

// AllowedHosts is the egress allow list. Only https requests to these exact
// hosts leave the service.
//
// Google's consent page (accounts.google.com) is deliberately not listed: only
// a browser visits it, never the service.
var AllowedHosts = []string{
	// Google: the token exchange and refresh, the check of which account
	// signed in, and the Gmail API itself.
	"oauth2.googleapis.com",
	"openidconnect.googleapis.com",
	"gmail.googleapis.com",
	// Apple Push Notification service, production and development.
	"api.push.apple.com",
	"api.sandbox.push.apple.com",
	// Orca's task-intake API, for Bugger reports (FOUNDING.md, follow-up C).
	"orca-api.fly.dev",
}

// ErrRefused is wrapped by every error for a request the allow list refuses.
var ErrRefused = errors.New("outbound request refused: host is not on the egress allow list")

// ErrRedirect is wrapped by the error for a redirect, which is always refused.
var ErrRedirect = errors.New("outbound redirect refused")

// Timeout bounds every outbound request made through NewClient.
const Timeout = 30 * time.Second

type transport struct {
	hosts map[string]bool
	next  http.RoundTripper
}

// RoundTrip refuses, before any connection, a request that is not https or
// whose host is not on the list.
func (t *transport) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Scheme != "https" || !t.hosts[strings.ToLower(r.URL.Hostname())] {
		if r.Body != nil {
			r.Body.Close()
		}
		return nil, fmt.Errorf("%w (%s://%s)", ErrRefused, r.URL.Scheme, r.URL.Host)
	}
	return t.next.RoundTrip(r)
}

// NewClient returns an HTTP client that reaches only AllowedHosts, over
// https, and never follows a redirect.
func NewClient() *http.Client {
	return newClient(AllowedHosts, http.DefaultTransport.(*http.Transport))
}

// NewClientTimeout is NewClient with timeout in place of Timeout, for a
// caller whose requests carry large bodies: the Orca client, whose uploads
// run to 52 MiB. Every other rule of the client is the same.
func NewClientTimeout(timeout time.Duration) *http.Client {
	c := NewClient()
	c.Timeout = timeout
	return c
}

// newClient wraps a copy of base, with any proxy switched off: the default
// transport honours HTTPS_PROXY, and a proxy is a host nobody put on the list
// that sees every request's destination. Tests pass their own base so a TLS
// stand-in can sit behind the same client production uses.
func newClient(hosts []string, base *http.Transport) *http.Client {
	allowed := make(map[string]bool, len(hosts))
	for _, h := range hosts {
		allowed[strings.ToLower(h)] = true
	}
	tr := base.Clone()
	tr.Proxy = nil
	return &http.Client{
		Timeout:   Timeout,
		Transport: &transport{hosts: allowed, next: tr},
		// A redirect is a request to a host we did not choose. Every hop
		// would pass through RoundTrip anyway, but none of these APIs should
		// redirect, so refusing outright is the clearer failure.
		CheckRedirect: func(req *http.Request, _ []*http.Request) error {
			return fmt.Errorf("%w (to %s://%s)", ErrRedirect, req.URL.Scheme, req.URL.Host)
		},
	}
}
