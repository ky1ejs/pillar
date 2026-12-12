package rules

import (
	"bytes"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestParseListKeepsKeepMDFormat(t *testing.T) {
	l, ignored, err := parseList(strings.NewReader(vipFile))
	if err != nil {
		t.Fatal(err)
	}
	if ignored != 1 {
		t.Errorf("ignored = %d, want 1", ignored)
	}
	for addr, want := range map[string]bool{
		"vip@example.com":                 true,
		"vip2@example.com":                true,
		"a@partner.example.com":           true,
		"a@deep.mail.partner.example.com": true,
		"a@notpartner.example.com":        false,
		"a@example.com":                   false,
		"not an address":                  false,
	} {
		if got := l.has(addr); got != want {
			t.Errorf("has(%q) = %v, want %v", addr, got, want)
		}
	}
}

func vipHarness(t *testing.T) (*VIPList, string, *bytes.Buffer) {
	path := filepath.Join(t.TempDir(), "vip.md")
	logs := &bytes.Buffer{}
	return NewVIPList(path, slog.New(slog.NewJSONHandler(logs, nil))), path, logs
}

func TestFR2VIPListIsReadAgainWhenItChanges(t *testing.T) {
	v, path, _ := vipHarness(t)
	write := func(body string, mod time.Time) {
		t.Helper()
		if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, mod, mod); err != nil {
			t.Fatal(err)
		}
	}
	t0 := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	write("- vip@example.com\n", t0)
	if !v.Has("vip@example.com") || v.Has("new@example.com") {
		t.Fatal("first read")
	}
	// Same size, new time: an edit that swaps one address for another.
	write("- new@example.com\n", t0.Add(time.Second))
	if v.Has("vip@example.com") || !v.Has("new@example.com") {
		t.Error("the edit did not take effect")
	}
	// Removing the file empties the list.
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if v.Has("new@example.com") {
		t.Error("a removed file still lists senders")
	}
}

func TestFR2MissingVIPListIsEmptyAndLoggedOnce(t *testing.T) {
	v, path, logs := vipHarness(t)
	for range 3 {
		if v.Has("vip@example.com") {
			t.Fatal("a missing list has a VIP")
		}
	}
	if n := strings.Count(logs.String(), "there is no VIP list"); n != 1 {
		t.Errorf("logged the missing list %d times, want once:\n%s", n, logs)
	}
	if err := os.WriteFile(path, []byte("- vip@example.com\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !v.Has("vip@example.com") {
		t.Error("the list made later was not read")
	}
}

func TestVIPListThatCantBeReadIsEmpty(t *testing.T) {
	v, path, logs := vipHarness(t)
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	v.Has("vip@example.com")
	v.Has("vip@example.com")
	if n := strings.Count(logs.String(), "not a plain file"); n != 1 {
		t.Errorf("logged a directory %d times, want once:\n%s", n, logs)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	big := "- vip@example.com\n" + strings.Repeat("prose\n", maxVIPBytes/6+1)
	if err := os.WriteFile(path, []byte(big), 0o600); err != nil {
		t.Fatal(err)
	}
	if v.Has("vip@example.com") {
		t.Error("an oversized list was read")
	}
	if !strings.Contains(logs.String(), "over 64 KiB") {
		t.Errorf("no log of the oversized list:\n%s", logs)
	}
}
