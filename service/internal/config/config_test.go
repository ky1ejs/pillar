package config

import (
	"log/slog"
	"testing"
	"time"
)

func env(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func TestDefaults(t *testing.T) {
	c, err := Load(env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if c.ListenAddr != ":8080" || c.LogLevel != slog.LevelInfo || c.ShutdownTimeout != 10*time.Second {
		t.Errorf("defaults = %+v", c)
	}
}

func TestReadsEnvironment(t *testing.T) {
	c, err := Load(env(map[string]string{
		"PILLAR_LISTEN_ADDR":      "127.0.0.1:9000",
		"PILLAR_LOG_LEVEL":        "DEBUG",
		"PILLAR_SHUTDOWN_TIMEOUT": "3s",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if c.ListenAddr != "127.0.0.1:9000" || c.LogLevel != slog.LevelDebug || c.ShutdownTimeout != 3*time.Second {
		t.Errorf("config = %+v", c)
	}
}

func TestRejectsBadValues(t *testing.T) {
	for _, m := range []map[string]string{
		{"PILLAR_LISTEN_ADDR": "8080"},
		{"PILLAR_LOG_LEVEL": "loud"},
		{"PILLAR_SHUTDOWN_TIMEOUT": "soon"},
		{"PILLAR_SHUTDOWN_TIMEOUT": "-1s"},
	} {
		if _, err := Load(env(m)); err == nil {
			t.Errorf("%v accepted", m)
		}
	}
}
