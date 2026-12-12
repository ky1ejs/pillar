package store

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func open(t *testing.T, path string) *Store {
	t.Helper()
	s, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

func TestMigratesAndKeepsHistoryIDAcrossReopen(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	s := open(t, path)
	if v, err := s.Version(ctx); err != nil || v != len(migrations) {
		t.Fatalf("version = %d, %v; want %d", v, err, len(migrations))
	}
	if _, ok, err := s.HistoryID(ctx); ok || err != nil {
		t.Fatalf("fresh store has a history id (ok=%v, err=%v)", ok, err)
	}
	if err := s.SetHistoryID(ctx, "100"); err != nil {
		t.Fatal(err)
	}
	if err := s.SetHistoryID(ctx, "250"); err != nil {
		t.Fatal(err)
	}
	s.Close()

	// Reopening runs no migration twice and keeps the row.
	s = open(t, path)
	if v, _ := s.Version(ctx); v != len(migrations) {
		t.Errorf("version after reopen = %d", v)
	}
	if id, ok, err := s.HistoryID(ctx); id != "250" || !ok || err != nil {
		t.Errorf("history id = %q, %v, %v; want 250", id, ok, err)
	}
}

// Open must open the file the path names, absolute or relative to the
// working folder, whatever URI syntax its name holds, and keep the pragmas.
func TestOpensExactlyTheNamedFileWithItsPragmas(t *testing.T) {
	ctx := context.Background()
	t.Chdir(t.TempDir())
	for _, name := range []string{"plain.db", "a?b.db", "a#b.db", "a%41b.db", "with space.db"} {
		abs := filepath.Join(t.TempDir(), name)
		for _, path := range []string{abs, name, filepath.Join("sub", name), "./" + filepath.Join("sub2", name), filepath.Join("..", filepath.Base(mustGetwd(t)), "sub3", name)} {
			if dir := filepath.Dir(path); dir != "." {
				if err := os.MkdirAll(dir, 0o755); err != nil {
					t.Fatal(err)
				}
			}
			s, err := Open(ctx, path)
			if err != nil {
				t.Errorf("%q: %v", path, err)
				continue
			}
			var mode string
			if err := s.db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil || mode != "wal" {
				t.Errorf("%q: journal_mode = %q, %v; want wal", path, mode, err)
			}
			s.Close()
			if _, err := os.Stat(path); err != nil {
				entries, _ := os.ReadDir(filepath.Dir(path))
				t.Errorf("%q: not created (%v); its folder holds %v", path, err, entries)
			}
		}
	}
}

func mustGetwd(t *testing.T) string {
	t.Helper()
	wd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	return wd
}

func TestRefusesANewerDatabase(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	s := open(t, path)
	if _, err := s.db.ExecContext(ctx, "PRAGMA user_version = 99"); err != nil {
		t.Fatal(err)
	}
	s.Close()
	if s, err := Open(ctx, path); err == nil {
		s.Close()
		t.Fatal("opened a database newer than this build")
	}
}

func TestEmittedAndPrune(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	now := time.Unix(1_800_000_000, 0)
	if err := s.MarkEmitted(ctx, "old", now.Add(-48*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := s.MarkEmitted(ctx, "new", now); err != nil {
		t.Fatal(err)
	}
	if err := s.MarkEmitted(ctx, "new", now); err != nil {
		t.Errorf("marking twice: %v", err)
	}
	if err := s.PruneEmitted(ctx, now.Add(-24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]bool{"old": false, "new": true, "never": false} {
		if got, err := s.Emitted(ctx, id); got != want || err != nil {
			t.Errorf("Emitted(%s) = %v, %v; want %v", id, got, err, want)
		}
	}
}
