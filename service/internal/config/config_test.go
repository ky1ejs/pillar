package config

import (
	"fmt"
	"log/slog"
	"strings"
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
	if c.ListenAddr != ":8080" || c.LogLevel != slog.LevelInfo || c.ShutdownTimeout != 10*time.Second ||
		c.DBPath != "/data/pillar.db" || c.PollInterval != 30*time.Second || c.FeedMaxAttempts != 5 {
		t.Errorf("defaults = %+v", c)
	}
}

func TestReadsEnvironment(t *testing.T) {
	c, err := Load(env(map[string]string{
		"PILLAR_LISTEN_ADDR":       "127.0.0.1:9000",
		"PILLAR_LOG_LEVEL":         "DEBUG",
		"PILLAR_SHUTDOWN_TIMEOUT":  "3s",
		"PILLAR_DB_PATH":           "/tmp/x.db",
		"PILLAR_POLL_INTERVAL":     "1m",
		"PILLAR_FEED_MAX_ATTEMPTS": "3",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if c.ListenAddr != "127.0.0.1:9000" || c.LogLevel != slog.LevelDebug || c.ShutdownTimeout != 3*time.Second ||
		c.DBPath != "/tmp/x.db" || c.PollInterval != time.Minute || c.FeedMaxAttempts != 3 {
		t.Errorf("config = %+v", c)
	}
}

func TestRejectsBadValues(t *testing.T) {
	for _, m := range []map[string]string{
		{"PILLAR_LISTEN_ADDR": "8080"},
		{"PILLAR_LISTEN_ADDR": ":99999"},
		{"PILLAR_LISTEN_ADDR": ":notaport"},
		{"PILLAR_LISTEN_ADDR": ":+80"},
		{"PILLAR_LISTEN_ADDR": "127.0.0.1:"},
		{"PILLAR_LOG_LEVEL": "loud"},
		{"PILLAR_SHUTDOWN_TIMEOUT": "soon"},
		{"PILLAR_SHUTDOWN_TIMEOUT": "-1s"},
		{"PILLAR_POLL_INTERVAL": "often"},
		{"PILLAR_POLL_INTERVAL": "100ms"},
		{"PILLAR_FEED_MAX_ATTEMPTS": "0"},
		{"PILLAR_FEED_MAX_ATTEMPTS": "-1"},
		{"PILLAR_FEED_MAX_ATTEMPTS": "abc"},
	} {
		_, err := Load(env(m))
		if err == nil {
			t.Errorf("%v accepted", m)
		}
		for k := range m {
			if err != nil && !strings.Contains(err.Error(), k) {
				t.Errorf("%v: error %q does not name %s", m, err, k)
			}
		}
	}
}

const testKeyHex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"

func TestAuthOffWhenUnset(t *testing.T) {
	c, err := Load(env(nil))
	if err != nil || c.Auth != nil {
		t.Errorf("Auth = %+v, %v; want nil", c.Auth, err)
	}
}

func TestReadsAuth(t *testing.T) {
	c, err := Load(env(map[string]string{
		"PILLAR_GOOGLE_CLIENT_ID":     "id.apps.example.com",
		"PILLAR_GOOGLE_CLIENT_SECRET": "made-up-secret",
		"PILLAR_TOKEN_KEY":            testKeyHex,
		"PILLAR_GOOGLE_ACCOUNT":       " Reader@Example.com ",
	}))
	if err != nil {
		t.Fatal(err)
	}
	a := c.Auth
	if a == nil || a.ClientID != "id.apps.example.com" || string(a.ClientSecret) != "made-up-secret" ||
		len(a.TokenKey) != 32 || a.Account != "reader@example.com" || a.TokenFile != DefaultTokenFile {
		t.Errorf("Auth = %#v", a)
	}
	c2, _ := Load(env(map[string]string{
		"PILLAR_GOOGLE_CLIENT_ID": "id", "PILLAR_GOOGLE_CLIENT_SECRET": "s", "PILLAR_TOKEN_KEY": testKeyHex,
		"PILLAR_TOKEN_FILE": "/elsewhere/token.json",
	}))
	if c2.Auth.TokenFile != "/elsewhere/token.json" || c2.Auth.Account != "" {
		t.Errorf("Auth = %#v", c2.Auth)
	}
}

func TestAuthRefusesPartsAndBadValues(t *testing.T) {
	for _, m := range []map[string]string{
		{"PILLAR_GOOGLE_CLIENT_ID": "id"},
		{"PILLAR_GOOGLE_CLIENT_ID": "id", "PILLAR_GOOGLE_CLIENT_SECRET": "s"},
		{"PILLAR_TOKEN_KEY": testKeyHex},
		{"PILLAR_GOOGLE_CLIENT_ID": "id", "PILLAR_GOOGLE_CLIENT_SECRET": "s", "PILLAR_TOKEN_KEY": "short"},
		{"PILLAR_GOOGLE_CLIENT_ID": "id", "PILLAR_GOOGLE_CLIENT_SECRET": "s", "PILLAR_TOKEN_KEY": testKeyHex, "PILLAR_GOOGLE_ACCOUNT": "nobody"},
	} {
		if _, err := Load(env(m)); err == nil {
			t.Errorf("%v accepted", m)
		}
	}
}

func TestSecretsPrintRedacted(t *testing.T) {
	c, _ := Load(env(map[string]string{
		"PILLAR_GOOGLE_CLIENT_ID": "id", "PILLAR_GOOGLE_CLIENT_SECRET": "made-up-secret", "PILLAR_TOKEN_KEY": testKeyHex,
	}))
	var b strings.Builder
	log := slog.New(slog.NewJSONHandler(&b, nil))
	log.Info("config", "auth", c.Auth, "secret", c.Auth.ClientSecret)
	for _, s := range []string{fmt.Sprintf("%v %+v %#v %s", *c.Auth, *c.Auth, *c.Auth, c.Auth.ClientSecret), b.String()} {
		if strings.Contains(s, "made-up-secret") || strings.Contains(s, "\\x00\\x01") {
			t.Errorf("a secret printed: %s", s)
		}
	}
}

func TestNotificationRuleSettings(t *testing.T) {
	c, err := Load(env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if c.VIPFile != "/data/vip.md" || c.DigestLabel != "Digest" {
		t.Errorf("defaults: VIPFile %q, DigestLabel %q", c.VIPFile, c.DigestLabel)
	}
	c, err = Load(env(map[string]string{"PILLAR_VIP_FILE": "/data/lists/vip.md", "PILLAR_DIGEST_LABEL": " Bulk reading "}))
	if err != nil {
		t.Fatal(err)
	}
	if c.VIPFile != "/data/lists/vip.md" || c.DigestLabel != "Bulk reading" {
		t.Errorf("set: VIPFile %q, DigestLabel %q", c.VIPFile, c.DigestLabel)
	}
}

func TestAPNs(t *testing.T) {
	c, err := Load(env(nil))
	if err != nil || c.APNs != nil || c.APNsTopic != "dev.kylejs.pillar" || c.APNsMaxUnknownFailures != 5 {
		t.Fatalf("defaults: %+v, %v", c, err)
	}
	c, err = Load(env(map[string]string{
		"PILLAR_APNS_KEY_FILE": "/run/secrets/apns.p8",
		"PILLAR_APNS_KEY_ID":   "ABCDE12345",
		"PILLAR_APNS_TEAM_ID":  "TEAM123456",
		"PILLAR_APNS_TOPIC":    "dev.kylejs.pillar.beta",

		"PILLAR_APNS_MAX_UNKNOWN_FAILURES": "2",
	}))
	if err != nil || *c.APNs != (APNs{"/run/secrets/apns.p8", "ABCDE12345", "TEAM123456"}) || c.APNsTopic != "dev.kylejs.pillar.beta" || c.APNsMaxUnknownFailures != 2 {
		t.Errorf("config = %+v %+v, %v", c, c.APNs, err)
	}
	for _, m := range []map[string]string{
		{"PILLAR_APNS_KEY_FILE": "/k.p8"},
		{"PILLAR_APNS_KEY_FILE": "/k.p8", "PILLAR_APNS_KEY_ID": "ABCDE12345"},
		{"PILLAR_APNS_KEY_FILE": "/k.p8", "PILLAR_APNS_KEY_ID": "abcde12345", "PILLAR_APNS_TEAM_ID": "TEAM123456"},
		{"PILLAR_APNS_KEY_FILE": "/k.p8", "PILLAR_APNS_KEY_ID": "ABCDE12345", "PILLAR_APNS_TEAM_ID": "TEAM12345"},
		{"PILLAR_APNS_TOPIC": "pillar"},
		{"PILLAR_APNS_MAX_UNKNOWN_FAILURES": "0"},
		{"PILLAR_APNS_MAX_UNKNOWN_FAILURES": "many"},
		{"PILLAR_APNS_TOPIC": "dev.kylejs.pillar/../x"},
	} {
		if _, err := Load(env(m)); err == nil {
			t.Errorf("%v accepted", m)
		}
	}
}

func TestReportSettings(t *testing.T) {
	c, err := Load(env(nil))
	if err != nil || c.ReportsDir != "/data/reports" || c.OrcaAPIKey != "" {
		t.Fatalf("defaults = %q %q %v", c.ReportsDir, c.OrcaAPIKey, err)
	}
	key := "orca_" + strings.Repeat("aZ0_-", 8) + "abc"
	c, err = Load(env(map[string]string{"PILLAR_REPORTS_DIR": "/srv/reports", "PILLAR_ORCA_API_KEY": key}))
	if err != nil || c.ReportsDir != "/srv/reports" || string(c.OrcaAPIKey) != key {
		t.Fatalf("config = %q, %v", c.ReportsDir, err)
	}
	if s := fmt.Sprintf("%v %+v", c.OrcaAPIKey, c); strings.Contains(s, key) {
		t.Errorf("the key printed: %s", s)
	}
	for _, bad := range []string{"not-a-key", "orca_short", key + "x", "Bearer " + key} {
		if _, err := Load(env(map[string]string{"PILLAR_ORCA_API_KEY": bad})); err == nil || strings.Contains(err.Error(), bad) {
			t.Errorf("key %q: err = %v", bad, err)
		}
	}
}
