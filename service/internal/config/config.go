// Package config reads the service's settings from environment variables.
// docs/service.md lists every variable; keep it in step with this file.
package config

import (
	"errors"
	"fmt"
	"log/slog"
	"net"
	"regexp"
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
	// DigestLabel names the label whose mail the notification rules keep silent.
	DigestLabel string
	// Auth is Google sign-in's settings, or nil when none of its variables
	// is set, in which case the sign-in endpoints answer 503.
	Auth *Auth
	// FeedMaxAttempts is how many non-retryable failures one message gets
	// before the change feed skips it.
	FeedMaxAttempts int
	// APNs is the push settings, or nil when none of the key's variables is
	// set, in which case pushes are off.
	APNs *APNs
	// APNsTopic is the app's bundle ID, which APNs takes as the topic.
	APNsTopic string
	// APNsMaxUnknownFailures is how many pushes in a row a device may have
	// refused for reasons the service doesn't know before it is disabled.
	APNsMaxUnknownFailures int
	// ReportsDir is the folder Bugger reports' screenshots wait in until
	// their reports are sent to Orca.
	ReportsDir string
	// OrcaAPIKey is the Orca workspace API key reports are sent with, or
	// empty, in which case reports are stored and not sent.
	OrcaAPIKey Secret
}

// APNs is the APNs key's settings (docs/service.md, "Pushes").
type APNs struct {
	// KeyFile is the .p8 auth key's path.
	KeyFile string
	// KeyID and TeamID are the key's ten-character id and the developer
	// team's.
	KeyID, TeamID string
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
	DefaultAPNsTopic       = "dev.kylejs.pillar"
	DefaultReportsDir      = "/data/reports"

	DefaultAPNsMaxUnknownFailures = 5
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
		APNsTopic:       DefaultAPNsTopic,

		APNsMaxUnknownFailures: DefaultAPNsMaxUnknownFailures,
		ReportsDir:             DefaultReportsDir,
	}
	if v := getenv("PILLAR_LISTEN_ADDR"); v != "" {
		// The port is checked here, not only at net.Listen, so that
		// check-config refuses what start would. A host name is not looked
		// up: that needs the network, and start is its only check.
		_, port, err := net.SplitHostPort(v)
		if err != nil || !portRe.MatchString(port) || mustAtoi(port) > 65535 {
			return Config{}, fmt.Errorf("PILLAR_LISTEN_ADDR must be host:port with a port from 0 to 65535, such as :8080, got %q", v)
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
	if v := strings.TrimSpace(getenv("PILLAR_APNS_TOPIC")); v != "" {
		if !topicRe.MatchString(v) {
			return Config{}, fmt.Errorf("PILLAR_APNS_TOPIC must be a bundle ID, such as %s, got %q", DefaultAPNsTopic, v)
		}
		c.APNsTopic = v
	}
	if v := getenv("PILLAR_APNS_MAX_UNKNOWN_FAILURES"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			return Config{}, fmt.Errorf("PILLAR_APNS_MAX_UNKNOWN_FAILURES must be a whole number of at least 1, such as 5, got %q", v)
		}
		c.APNsMaxUnknownFailures = n
	}
	if v := getenv("PILLAR_REPORTS_DIR"); v != "" {
		c.ReportsDir = v
	}
	if v := getenv("PILLAR_ORCA_API_KEY"); v != "" {
		if !orcaKeyRe.MatchString(v) {
			return Config{}, errors.New("PILLAR_ORCA_API_KEY must be an Orca API key: orca_ and 43 URL-safe characters")
		}
		c.OrcaAPIKey = Secret(v)
	}
	if c.APNs, err = loadAPNs(getenv); err != nil {
		return Config{}, err
	}
	return c, nil
}

var (
	appleIDRe = regexp.MustCompile(`^[A-Z0-9]{10}$`)
	topicRe   = regexp.MustCompile(`^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$`)
	orcaKeyRe = regexp.MustCompile(`^orca_[A-Za-z0-9_-]{43}$`)
	portRe    = regexp.MustCompile(`^[0-9]{1,5}$`)
)

// mustAtoi converts what portRe matched.
func mustAtoi(s string) int {
	n, _ := strconv.Atoi(s)
	return n
}

// loadAPNs reads the APNs key's settings. The file, key id and team id come
// as a set: none of them turns pushes off, some of them is a mistake.
func loadAPNs(getenv func(string) string) (*APNs, error) {
	a := &APNs{KeyFile: getenv("PILLAR_APNS_KEY_FILE"), KeyID: getenv("PILLAR_APNS_KEY_ID"), TeamID: getenv("PILLAR_APNS_TEAM_ID")}
	if a.KeyFile == "" && a.KeyID == "" && a.TeamID == "" {
		return nil, nil
	}
	if a.KeyFile == "" || a.KeyID == "" || a.TeamID == "" {
		return nil, errors.New("pushes need PILLAR_APNS_KEY_FILE, PILLAR_APNS_KEY_ID and PILLAR_APNS_TEAM_ID together")
	}
	// The key pasted in place of its path would otherwise reach an error
	// message as the "path". The message names the variable, never the value.
	if strings.ContainsAny(a.KeyFile, "\r\n") || strings.Contains(a.KeyFile, "-----") {
		return nil, errors.New("PILLAR_APNS_KEY_FILE must be the .p8 file's path, not the key itself")
	}
	if !appleIDRe.MatchString(a.KeyID) || !appleIDRe.MatchString(a.TeamID) {
		return nil, errors.New("PILLAR_APNS_KEY_ID and PILLAR_APNS_TEAM_ID must each be ten capital letters or digits")
	}
	return a, nil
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
