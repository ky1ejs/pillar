// Package config reads the service's settings from environment variables.
// docs/service.md lists every variable; keep it in step with this file.
package config

import (
	"errors"
	"fmt"
	"log/slog"
	"net"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ky1ejs/pillar/service/internal/auth"
)

// Config is the service's settings.
type Config struct {
	// ListenAddr is the host:port the HTTP server listens on.
	ListenAddr string
	// LogLevel is the lowest level logged.
	LogLevel slog.Level
	// ShutdownTimeout bounds how long in-flight requests get to finish
	// after SIGTERM.
	ShutdownTimeout time.Duration
	// DBPath is the SQLite database file.
	DBPath string
	// PollInterval is how often the change feed polls Gmail.
	PollInterval time.Duration
	// VIPFile is the VIP list, in Keep.md's format. A missing file is an
	// empty list.
	VIPFile string
	// DigestLabel names the label whose mail the notification rules ignore.
	DigestLabel string
	// Auth is Google sign-in's settings, or nil when none of its variables
	// is set, in which case the sign-in endpoints answer 503.
	Auth *Auth
	// FeedMaxAttempts is how many non-retryable failures one message gets
	// before the change feed skips it.
	FeedMaxAttempts int
}

// Auth is Google sign-in's settings (docs/service.md, "Sign-in").
type Auth struct {
	// ClientID and ClientSecret are the Google web client's, which the app's
	// server code is issued to.
	ClientID     string
	ClientSecret Secret
	// TokenKey is the 32-byte key the refresh token is sealed under.
	TokenKey Secret
	// TokenFile is where the sealed refresh token lives.
	TokenFile string
	// Account, if not empty, is the only Google account that may sign in.
	Account string
}

// Secret is a value that must never reach a log: it prints as [redacted].
type Secret string

func (Secret) String() string                 { return "[redacted]" }
func (Secret) GoString() string               { return "[redacted]" }
func (Secret) LogValue() slog.Value           { return slog.StringValue("[redacted]") }
func (s Secret) MarshalText() ([]byte, error) { return []byte("[redacted]"), nil }

// DefaultTokenFile is where the sealed token lives unless PILLAR_TOKEN_FILE
// says otherwise: the data volume the container mounts at /data.
const DefaultTokenFile = "/data/google-token.json"

// Defaults used when a variable is unset or empty.
const (
	DefaultListenAddr      = ":8080"
	DefaultShutdownTimeout = 10 * time.Second
	DefaultDBPath          = "/data/pillar.db"
	DefaultPollInterval    = 30 * time.Second
	DefaultFeedMaxAttempts = 5
	DefaultVIPFile         = "/data/vip.md"
	DefaultDigestLabel     = "Digest"
)

// Load reads the configuration through getenv, which is os.Getenv in
// production and a map in tests.
func Load(getenv func(string) string) (Config, error) {
	c := Config{
		ListenAddr:      DefaultListenAddr,
		LogLevel:        slog.LevelInfo,
		ShutdownTimeout: DefaultShutdownTimeout,
		DBPath:          DefaultDBPath,
		PollInterval:    DefaultPollInterval,

		FeedMaxAttempts: DefaultFeedMaxAttempts,
		VIPFile:         DefaultVIPFile,
		DigestLabel:     DefaultDigestLabel,
	}
	if v := getenv("PILLAR_LISTEN_ADDR"); v != "" {
		if _, _, err := net.SplitHostPort(v); err != nil {
			return Config{}, fmt.Errorf("PILLAR_LISTEN_ADDR must be host:port, such as :8080, got %q", v)
		}
		c.ListenAddr = v
	}
	if v := getenv("PILLAR_LOG_LEVEL"); v != "" {
		if err := c.LogLevel.UnmarshalText([]byte(strings.ToLower(v))); err != nil {
			return Config{}, fmt.Errorf("PILLAR_LOG_LEVEL must be debug, info, warn or error, got %q", v)
		}
	}
	if v := getenv("PILLAR_SHUTDOWN_TIMEOUT"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return Config{}, fmt.Errorf("PILLAR_SHUTDOWN_TIMEOUT must be a positive duration, such as 10s, got %q", v)
		}
		c.ShutdownTimeout = d
	}
	if v := getenv("PILLAR_DB_PATH"); v != "" {
		c.DBPath = v
	}
	if v := getenv("PILLAR_POLL_INTERVAL"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d < time.Second {
			return Config{}, fmt.Errorf("PILLAR_POLL_INTERVAL must be a duration of at least 1s, such as 30s, got %q", v)
		}
		c.PollInterval = d
	}
	if v := getenv("PILLAR_VIP_FILE"); v != "" {
		c.VIPFile = v
	}
	if v := strings.TrimSpace(getenv("PILLAR_DIGEST_LABEL")); v != "" {
		c.DigestLabel = v
	}
	a, err := loadAuth(getenv)
	if err != nil {
		return Config{}, err
	}
	c.Auth = a
	if v := getenv("PILLAR_FEED_MAX_ATTEMPTS"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			return Config{}, fmt.Errorf("PILLAR_FEED_MAX_ATTEMPTS must be a whole number of at least 1, such as 5, got %q", v)
		}
		c.FeedMaxAttempts = n
	}
	return c, nil
}

// loadAuth reads sign-in's settings. The client ID, secret and key come as
// a set: none of them leaves sign-in off, some of them is a mistake.
func loadAuth(getenv func(string) string) (*Auth, error) {
	id, secret, key := getenv("PILLAR_GOOGLE_CLIENT_ID"), getenv("PILLAR_GOOGLE_CLIENT_SECRET"), getenv("PILLAR_TOKEN_KEY")
	if id == "" && secret == "" && key == "" {
		return nil, nil
	}
	var missing []string
	for name, v := range map[string]string{"PILLAR_GOOGLE_CLIENT_ID": id, "PILLAR_GOOGLE_CLIENT_SECRET": secret, "PILLAR_TOKEN_KEY": key} {
		if v == "" {
			missing = append(missing, name)
		}
	}
	if len(missing) > 0 {
		sort.Strings(missing)
		return nil, fmt.Errorf("sign-in needs PILLAR_GOOGLE_CLIENT_ID, PILLAR_GOOGLE_CLIENT_SECRET and PILLAR_TOKEN_KEY together; missing %s", strings.Join(missing, ", "))
	}
	k, err := auth.ParseKey(key)
	if err != nil {
		return nil, fmt.Errorf("PILLAR_TOKEN_KEY %v", err)
	}
	a := &Auth{
		ClientID:     id,
		ClientSecret: Secret(secret),
		TokenKey:     Secret(k),
		TokenFile:    DefaultTokenFile,
		Account:      strings.ToLower(strings.TrimSpace(getenv("PILLAR_GOOGLE_ACCOUNT"))),
	}
	if a.Account != "" && !strings.Contains(a.Account, "@") {
		return nil, errors.New("PILLAR_GOOGLE_ACCOUNT must be an email address")
	}
	if v := getenv("PILLAR_TOKEN_FILE"); v != "" {
		a.TokenFile = v
	}
	return a, nil
}
