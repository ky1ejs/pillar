// Package token is the contract between whatever holds the Google sign-in
// and the code that calls Gmail with it. It imports nothing of the service,
// so both sides can depend on it without a cycle.
package token

import (
	"context"
	"errors"
)

// ErrSignedOut means there is no usable Google sign-in: none was made, or
// Google revoked it. Callers wait for a sign-in rather than retry.
var ErrSignedOut = errors.New("signed out of Google")

// Source hands out a current Google access token.
type Source interface {
	// AccessToken returns a token valid for at least the next request, or an
	// error wrapping ErrSignedOut.
	AccessToken(ctx context.Context) (string, error)
}

// None is a Source with no sign-in: every call returns ErrSignedOut.
type None struct{}

// AccessToken returns ErrSignedOut.
func (None) AccessToken(context.Context) (string, error) { return "", ErrSignedOut }

// Invalidator is a Source that can drop a cached access token Gmail refused,
// so the next AccessToken call gets a fresh one. Callers find it with a type
// assertion; a Source without it is not asked.
type Invalidator interface {
	Invalidate()
}

// Refuser is a Source that can be told Gmail still refused a token it had just
// refreshed: the grant is no longer good, and the Source reports ErrSignedOut
// until a sign-in replaces it.
type Refuser interface {
	Refuse()
}
