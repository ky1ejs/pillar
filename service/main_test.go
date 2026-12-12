package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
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
