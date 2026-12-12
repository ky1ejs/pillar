package auth

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func testKey(t *testing.T) []byte {
	t.Helper()
	k := make([]byte, 32)
	if _, err := rand.Read(k); err != nil {
		t.Fatal(err)
	}
	return k
}

func newTestStore(t *testing.T, path string, key []byte, allowed string) *Store {
	t.Helper()
	s, err := NewStore(path, key, allowed)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestStoreRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "data", "google-token.json")
	s := newTestStore(t, path, testKey(t), "reader@example.com")

	if _, _, err := s.Load(); !errors.Is(err, ErrNoToken) {
		t.Fatalf("empty store: err = %v, want ErrNoToken", err)
	}
	if err := s.Save("Reader@Example.com", "refresh-secret", "scope-a scope-b"); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Errorf("file mode = %o, want 600", info.Mode().Perm())
	}
	if dir, _ := os.Stat(filepath.Dir(path)); dir.Mode().Perm() != 0o700 {
		t.Errorf("dir mode = %o, want 700", dir.Mode().Perm())
	}
	raw, _ := os.ReadFile(path)
	if strings.Contains(string(raw), "refresh-secret") {
		t.Error("refresh token is on disk in plaintext")
	}
	account, got, err := s.Load()
	if err != nil || got != "refresh-secret" || account != "reader@example.com" {
		t.Fatalf("Load = %q, %q, %v", account, got, err)
	}
	if leftovers, _ := filepath.Glob(filepath.Join(filepath.Dir(path), ".google-token-*")); len(leftovers) != 0 {
		t.Errorf("temp files left behind: %v", leftovers)
	}

	// A second save replaces the first.
	if err := s.Save("reader@example.com", "refresh-secret-2", ""); err != nil {
		t.Fatal(err)
	}
	if _, got, _ := s.Load(); got != "refresh-secret-2" {
		t.Errorf("after second save, Load = %q", got)
	}
}

func TestStoreWithNoAllowedAccountBindsTheSavedOne(t *testing.T) {
	path := filepath.Join(t.TempDir(), "google-token.json")
	key := testKey(t)
	if err := newTestStore(t, path, key, "").Save("anyone@example.com", "r", ""); err != nil {
		t.Fatal(err)
	}
	if a, r, err := newTestStore(t, path, key, "").Load(); err != nil || a != "anyone@example.com" || r != "r" {
		t.Errorf("Load = %q, %q, %v", a, r, err)
	}
}

func TestStoreRefusesWrongKeyAccountOrBytes(t *testing.T) {
	path := filepath.Join(t.TempDir(), "google-token.json")
	key := testKey(t)
	if err := newTestStore(t, path, key, "reader@example.com").Save("reader@example.com", "refresh-secret", "s"); err != nil {
		t.Fatal(err)
	}
	original, _ := os.ReadFile(path)
	restore := func() { os.WriteFile(path, original, 0o600) }

	t.Run("wrong key", func(t *testing.T) {
		if _, _, err := newTestStore(t, path, testKey(t), "reader@example.com").Load(); !errors.Is(err, ErrTokenUnreadable) {
			t.Errorf("err = %v, want ErrTokenUnreadable", err)
		}
	})

	t.Run("wrong account", func(t *testing.T) {
		if _, _, err := newTestStore(t, path, key, "other@example.com").Load(); !errors.Is(err, ErrTokenAccount) {
			t.Errorf("err = %v, want ErrTokenAccount", err)
		}
	})

	t.Run("relabelled account", func(t *testing.T) {
		// Editing the account field to match doesn't help: the account is
		// bound in as additional authenticated data.
		defer restore()
		var f tokenFile
		json.Unmarshal(original, &f)
		f.Account = "other@example.com"
		edited, _ := json.Marshal(f)
		os.WriteFile(path, edited, 0o600)
		if _, _, err := newTestStore(t, path, key, "other@example.com").Load(); !errors.Is(err, ErrTokenUnreadable) {
			t.Errorf("err = %v, want ErrTokenUnreadable", err)
		}
	})

	t.Run("tampered ciphertext", func(t *testing.T) {
		defer restore()
		var f tokenFile
		json.Unmarshal(original, &f)
		sealed, _ := base64.RawURLEncoding.DecodeString(f.Sealed)
		sealed[len(sealed)-1] ^= 0x01
		f.Sealed = base64.RawURLEncoding.EncodeToString(sealed)
		edited, _ := json.Marshal(f)
		os.WriteFile(path, edited, 0o600)
		if _, _, err := newTestStore(t, path, key, "reader@example.com").Load(); !errors.Is(err, ErrTokenUnreadable) {
			t.Errorf("err = %v, want ErrTokenUnreadable", err)
		}
	})

	t.Run("truncated and garbage", func(t *testing.T) {
		defer restore()
		for _, body := range []string{`{"version":1,"account":"reader@example.com","sealed":"AA"}`, "not json"} {
			os.WriteFile(path, []byte(body), 0o600)
			if _, _, err := newTestStore(t, path, key, "reader@example.com").Load(); !errors.Is(err, ErrTokenUnreadable) {
				t.Errorf("%q: err = %v, want ErrTokenUnreadable", body, err)
			}
		}
	})

	t.Run("save for another account", func(t *testing.T) {
		defer restore()
		if err := newTestStore(t, path, key, "reader@example.com").Save("other@example.com", "x", ""); !errors.Is(err, ErrTokenAccount) {
			t.Errorf("err = %v, want ErrTokenAccount", err)
		}
	})
}

func TestParseKey(t *testing.T) {
	for _, bad := range []string{"", "short", strings.Repeat("a", 63), strings.Repeat("zz", 32), base64.StdEncoding.EncodeToString(make([]byte, 16))} {
		if _, err := ParseKey(bad); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	if _, err := ParseKey(strings.Repeat("ab", 32)); err != nil {
		t.Errorf("hex key refused: %v", err)
	}
	if _, err := ParseKey(base64.StdEncoding.EncodeToString(make([]byte, 32)) + "\n"); err != nil {
		t.Errorf("base64 key refused: %v", err)
	}
	if _, err := NewStore("x", make([]byte, 16), ""); err == nil {
		t.Error("NewStore accepted a 16-byte key")
	}
}
