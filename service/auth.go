package main

import (
	"log/slog"
	"time"

	"github.com/ky1ejs/pillar/service/internal/auth"
	"github.com/ky1ejs/pillar/service/internal/config"
	"github.com/ky1ejs/pillar/service/internal/egress"
)

// newSession builds Google sign-in from its settings, or returns nil when
// they are unset. Its Google client is the egress client, like every
// outbound call.
func newSession(a *config.Auth, log *slog.Logger) (*auth.Session, error) {
	if a == nil {
		log.Warn("sign-in is off: PILLAR_GOOGLE_CLIENT_ID, PILLAR_GOOGLE_CLIENT_SECRET and PILLAR_TOKEN_KEY are unset")
		return nil, nil
	}
	if a.Account == "" {
		log.Warn("PILLAR_GOOGLE_ACCOUNT is unset: any Google account that reaches the service can sign in")
	}
	store, err := auth.NewStore(a.TokenFile, []byte(a.TokenKey), a.Account)
	if err != nil {
		return nil, err
	}
	google := auth.NewGoogle(a.ClientID, string(a.ClientSecret), egress.NewClient())
	return auth.NewSession(google, store, log, time.Now), nil
}
