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

func TestOpensExactlyTheNamedFileWithItsPragmas(t *testing.T) {
	ctx := context.Background()
	for _, name := range []string{"a?b.db", "a#b.db", "a%41b.db", "with space.db"} {
		dir := t.TempDir()
		s := open(t, filepath.Join(dir, name))
		var mode string
		if err := s.db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil || mode != "wal" {
			t.Errorf("%q: journal_mode = %q, %v; want wal", name, mode, err)
		}
		if _, err := os.Stat(filepath.Join(dir, name)); err != nil {
			entries, _ := os.ReadDir(dir)
			t.Errorf("%q: not created (%v); folder holds %v", name, err, entries)
		}
	}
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
