package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns/apnstest"
)

// syncBuffer lets the test read the logs while run writes them.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func TestServesHealthAndStopsOnSIGTERM(t *testing.T) {
	env := map[string]string{"PILLAR_LISTEN_ADDR": "127.0.0.1:0", "PILLAR_DB_PATH": filepath.Join(t.TempDir(), "pillar.db")}
	var logs syncBuffer
	addrs := make(chan net.Addr, 1)
	done := make(chan error, 1)
	go func() {
		done <- run(context.Background(), func(k string) string { return env[k] }, &logs, func(a net.Addr) { addrs <- a })
	}()

	var addr net.Addr
	select {
	case addr = <-addrs:
	case err := <-done:
		t.Fatalf("run returned early: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("server never became ready")
	}

	resp, err := http.Get("http://" + addr.String() + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	var body struct {
		Status  string `json:"status"`
		Version string `json:"version"`
	}
	json.NewDecoder(resp.Body).Decode(&body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || body.Status != "ok" || body.Version != version {
		t.Errorf("healthz = %d %+v", resp.StatusCode, body)
	}

	// The snooze endpoints are wired to the scheduler, which, signed out,
	// keeps the snooze.
	req, _ := http.NewRequest(http.MethodPut, "http://"+addr.String()+"/v1/snoozes/18c0ffee", strings.NewReader(`{"return_at":"2020-01-01T00:00:00Z"}`))
	req.Header.Set("Content-Type", "application/json")
	if resp, err := http.DefaultClient.Do(req); err != nil || resp.StatusCode != http.StatusNoContent {
		t.Fatalf("PUT snooze = %v, %v", resp, err)
	}
	if resp, err := http.Get("http://" + addr.String() + "/v1/snoozes"); err != nil {
		t.Fatal(err)
	} else {
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if !strings.Contains(string(b), `"thread_id":"18c0ffee"`) {
			t.Errorf("GET snoozes = %s", b)
		}
	}

	if err := syscall.Kill(syscall.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("run after SIGTERM: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("run did not return after SIGTERM")
	}

	// Every log line is one JSON object, and the last says it stopped.
	var last map[string]any
	sc := bufio.NewScanner(bytes.NewReader([]byte(logs.String())))
	for sc.Scan() {
		last = nil
		if err := json.Unmarshal(sc.Bytes(), &last); err != nil {
			t.Errorf("log line is not JSON: %q", sc.Text())
		}
	}
	if last["msg"] != "stopped" {
		t.Errorf("last log line = %v, want msg stopped", last)
	}
	// With no APNs key the service still starts, and says once that pushes
	// are off.
	if n := strings.Count(logs.String(), "pushes are off"); n != 1 {
		t.Errorf("logged that pushes are off %d times, want once", n)
	}
	// Nor an Orca key: reports are stored, and that is said once.
	if n := strings.Count(logs.String(), "Orca intake is off"); n != 1 {
		t.Errorf("logged that Orca intake is off %d times, want once", n)
	}
}

func TestBadConfigFailsToStart(t *testing.T) {
	env := map[string]string{"PILLAR_LISTEN_ADDR": "nope"}
	err := run(context.Background(), func(k string) string { return env[k] }, &bytes.Buffer{}, nil)
	if err == nil {
		t.Fatal("run accepted a bad listen address")
	}
}

func TestServesSignInStatusWhenConfigured(t *testing.T) {
	env := map[string]string{
		"PILLAR_LISTEN_ADDR":          "127.0.0.1:0",
		"PILLAR_DB_PATH":              filepath.Join(t.TempDir(), "pillar.db"),
		"PILLAR_GOOGLE_CLIENT_ID":     "made-up.apps.example.com",
		"PILLAR_GOOGLE_CLIENT_SECRET": "made-up-secret",
		"PILLAR_TOKEN_KEY":            "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
		"PILLAR_GOOGLE_ACCOUNT":       "reader@example.com",
		"PILLAR_TOKEN_FILE":           t.TempDir() + "/google-token.json",
	}
	ctx, cancel := context.WithCancel(context.Background())
	var logs syncBuffer
	addrs := make(chan net.Addr, 1)
	done := make(chan error, 1)
	go func() {
		done <- run(ctx, func(k string) string { return env[k] }, &logs, func(a net.Addr) { addrs <- a })
	}()
	var addr net.Addr
	select {
	case addr = <-addrs:
	case err := <-done:
		t.Fatalf("run returned early: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("server never became ready")
	}

	resp, err := http.Get("http://" + addr.String() + "/v1/auth/status")
	if err != nil {
		t.Fatal(err)
	}
	var body map[string]bool
	json.NewDecoder(resp.Body).Decode(&body)
	resp.Body.Close()
	if !body["configured"] || body["signed_in"] {
		t.Errorf("status = %v, want configured and signed out", body)
	}

	cancel()
	if err := <-done; err != nil {
		t.Errorf("run: %v", err)
	}
	if strings.Contains(logs.String(), "made-up-secret") || strings.Contains(logs.String(), "reader@example.com") {
		t.Errorf("logs hold a secret or the account:\n%s", logs.String())
	}
}

// checkEnv is a full set of made-up settings that check-config accepts, with
// sign-in, pushes and Orca intake all on.
func checkEnv(t *testing.T) map[string]string {
	t.Helper()
	dir := t.TempDir()
	_, p8 := apnstest.Key(t)
	if err := os.WriteFile(filepath.Join(dir, "AuthKey_ABCDE12345.p8"), p8, 0o400); err != nil {
		t.Fatal(err)
	}
	return map[string]string{
		"PILLAR_GOOGLE_CLIENT_ID":     "made-up.apps.example.com",
		"PILLAR_GOOGLE_CLIENT_SECRET": "made-up-client-secret",
		"PILLAR_TOKEN_KEY":            "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
		"PILLAR_GOOGLE_ACCOUNT":       "reader@example.com",
		"PILLAR_APNS_KEY_FILE":        filepath.Join(dir, "AuthKey_ABCDE12345.p8"),
		"PILLAR_APNS_KEY_ID":          "ABCDE12345",
		"PILLAR_APNS_TEAM_ID":         "TEAM123456",
		"PILLAR_ORCA_API_KEY":         "orca_" + strings.Repeat("A", 43),
		// Where the service would keep its data: check-config must leave
		// these alone.
		"PILLAR_DB_PATH":     filepath.Join(dir, "data", "pillar.db"),
		"PILLAR_TOKEN_FILE":  filepath.Join(dir, "data", "google-token.json"),
		"PILLAR_REPORTS_DIR": filepath.Join(dir, "data", "reports"),
		// A port check-config must not open.
		"PILLAR_LISTEN_ADDR": "127.0.0.1:1",
	}
}

func runCheck(t *testing.T, env map[string]string, args ...string) (code int, stdout, stderr string) {
	t.Helper()
	if args == nil {
		args = []string{"check-config"}
	}
	var out, errOut bytes.Buffer
	code = command(context.Background(), args, func(k string) string { return env[k] }, &out, &errOut)
	return code, out.String(), errOut.String()
}

func TestCheckConfigAcceptsWhatTheServiceStartsWith(t *testing.T) {
	env := checkEnv(t)
	code, out, errOut := runCheck(t, env)
	if code != 0 || errOut != "" {
		t.Fatalf("check-config = %d, stderr %q", code, errOut)
	}
	if want := "config ok: sign-in on, pushes on, Orca intake on\n"; out != want {
		t.Errorf("stdout = %q, want %q", out, want)
	}
	// It touched no data: the folder the database, token and reports would
	// live in was never made.
	if _, err := os.Stat(filepath.Dir(env["PILLAR_DB_PATH"])); !os.IsNotExist(err) {
		t.Errorf("check-config made the data folder: %v", err)
	}
	for _, secret := range []string{env["PILLAR_GOOGLE_CLIENT_SECRET"], env["PILLAR_TOKEN_KEY"], env["PILLAR_ORCA_API_KEY"]} {
		if strings.Contains(out, secret) {
			t.Errorf("stdout holds a secret: %q", out)
		}
	}
}

func TestCheckConfigWithNothingSet(t *testing.T) {
	code, out, errOut := runCheck(t, map[string]string{})
	if code != 0 || errOut != "" || out != "config ok: sign-in off, pushes off, Orca intake off\n" {
		t.Errorf("check-config = %d, %q, %q", code, out, errOut)
	}
}

// Each case is a setting the service refuses at start. check-config refuses
// it too, says why on stderr, and quotes no secret or key.
func TestCheckConfigRefusesWhatTheServiceRefuses(t *testing.T) {
	cases := map[string]func(t *testing.T, env map[string]string){
		"empty APNs key": func(t *testing.T, env map[string]string) {
			writeKey(t, env, nil)
		},
		"APNs key that isn't PEM": func(t *testing.T, env map[string]string) {
			writeKey(t, env, []byte("not a key\n"))
		},
		"APNs key on another curve": func(t *testing.T, env map[string]string) {
			k, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
			if err != nil {
				t.Fatal(err)
			}
			der, _ := x509.MarshalPKCS8PrivateKey(k)
			writeKey(t, env, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
		},
		"missing APNs key file": func(t *testing.T, env map[string]string) {
			env["PILLAR_APNS_KEY_FILE"] += ".missing"
		},
		"APNs set partly": func(t *testing.T, env map[string]string) {
			delete(env, "PILLAR_APNS_TEAM_ID")
		},
		"sign-in set partly": func(t *testing.T, env map[string]string) {
			delete(env, "PILLAR_TOKEN_KEY")
		},
		"short token key": func(t *testing.T, env map[string]string) {
			env["PILLAR_TOKEN_KEY"] = "c2hvcnQ="
		},
		"bad Orca key": func(t *testing.T, env map[string]string) {
			env["PILLAR_ORCA_API_KEY"] = "orca_tooshort"
		},
		"bad log level": func(t *testing.T, env map[string]string) {
			env["PILLAR_LOG_LEVEL"] = "loud"
		},
		"port out of range": func(t *testing.T, env map[string]string) {
			env["PILLAR_LISTEN_ADDR"] = ":99999"
		},
		"port that isn't a number": func(t *testing.T, env map[string]string) {
			env["PILLAR_LISTEN_ADDR"] = ":notaport"
		},
		// The key pasted where its path belongs: refused, and never printed.
		"the key itself in place of its path": func(t *testing.T, env map[string]string) {
			b, err := os.ReadFile(env["PILLAR_APNS_KEY_FILE"])
			if err != nil {
				t.Fatal(err)
			}
			env["PILLAR_APNS_KEY_FILE"] = string(b)
		},
	}
	for name, breakIt := range cases {
		t.Run(name, func(t *testing.T) {
			env := checkEnv(t)
			breakIt(t, env)
			code, out, errOut := runCheck(t, env)
			if code != 1 || out != "" || !strings.HasPrefix(errOut, "pillar-service: ") {
				t.Fatalf("check-config = %d, stdout %q, stderr %q", code, out, errOut)
			}
			for _, secret := range []string{env["PILLAR_GOOGLE_CLIENT_SECRET"], env["PILLAR_TOKEN_KEY"], env["PILLAR_ORCA_API_KEY"], "BEGIN"} {
				if secret != "" && strings.Contains(errOut, secret) {
					t.Errorf("stderr holds a secret or the key: %q", errOut)
				}
			}
			// The service itself refuses the same settings, with the same
			// error, before it opens anything. Cases about the listen
			// address keep theirs; the rest get a free port, so a wrongly
			// accepted setting can't start a server on 127.0.0.1:1.
			if !strings.HasPrefix(name, "port") {
				env["PILLAR_LISTEN_ADDR"] = "127.0.0.1:0"
			}
			err := run(context.Background(), func(k string) string { return env[k] }, io.Discard, nil)
			if err == nil || "pillar-service: "+err.Error()+"\n" != errOut {
				t.Errorf("run = %v, want the error check-config printed (%q)", err, errOut)
			}
			if _, err := os.Stat(filepath.Dir(env["PILLAR_DB_PATH"])); !os.IsNotExist(err) {
				t.Errorf("the data folder was made: %v", err)
			}
		})
	}
}

func writeKey(t *testing.T, env map[string]string, b []byte) {
	t.Helper()
	p := env["PILLAR_APNS_KEY_FILE"]
	os.Chmod(p, 0o600)
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestCommandUsage(t *testing.T) {
	for _, args := range [][]string{{"serve"}, {"check-config", "extra"}, {"-check-config"}} {
		code, out, errOut := runCheck(t, nil, args...)
		if code != 2 || out != "" || !strings.HasPrefix(errOut, "usage: pillar-service") {
			t.Errorf("%v = %d, %q, %q", args, code, out, errOut)
		}
	}
	code, out, _ := runCheck(t, nil, "--help")
	if code != 0 || !strings.HasPrefix(out, "usage: pillar-service") {
		t.Errorf("--help = %d, %q", code, out)
	}
}
