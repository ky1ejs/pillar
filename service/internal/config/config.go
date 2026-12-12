// Package config reads the service's settings from environment variables.
// docs/service.md lists every variable; keep it in step with this file.
package config

import (
	"fmt"
	"log/slog"
	"net"
	"strings"
	"time"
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
}

// Defaults used when a variable is unset or empty.
const (
	DefaultListenAddr      = ":8080"
	DefaultShutdownTimeout = 10 * time.Second
	DefaultDBPath          = "/data/pillar.db"
	DefaultPollInterval    = 30 * time.Second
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
	return c, nil
}
