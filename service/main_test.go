package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"path/filepath"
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
}

func TestBadConfigFailsToStart(t *testing.T) {
	env := map[string]string{"PILLAR_LISTEN_ADDR": "nope"}
	err := run(context.Background(), func(k string) string { return env[k] }, &bytes.Buffer{}, nil)
	if err == nil {
		t.Fatal("run accepted a bad listen address")
	}
}
