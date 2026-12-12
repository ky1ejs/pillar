package store

import (
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"strconv"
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

func TestFailuresAndSkips(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	s := open(t, path)
	t0 := time.Unix(1_000_000, 0)

	for want := 1; want <= 3; want++ {
		if n, err := s.RecordFailure(ctx, "m1", t0); err != nil || n != want {
			t.Fatalf("RecordFailure = %d, %v; want %d", n, err, want)
		}
	}
	if n, _ := s.RecordFailure(ctx, "m2", t0); n != 1 {
		t.Errorf("a second message starts at %d, want 1", n)
	}
	if _, ok, err := s.Skipped(ctx, "m1"); ok || err != nil {
		t.Fatalf("Skipped before Skip = %v, %v", ok, err)
	}
	if err := s.Skip(ctx, "m1", "handler_error", t0); err != nil {
		t.Fatal(err)
	}
	if err := s.Skip(ctx, "m1", "other", t0); err != nil { // a second skip changes nothing
		t.Fatal(err)
	}
	s.Close()

	// Counts and skips survive a reopen; Skip cleared m1's count.
	s = open(t, path)
	if r, ok, err := s.Skipped(ctx, "m1"); err != nil || !ok || r != "handler_error" {
		t.Fatalf("Skipped = %q, %v, %v", r, ok, err)
	}
	if n, _ := s.RecordFailure(ctx, "m1", t0); n != 1 {
		t.Errorf("count after Skip = %d, want 1", n)
	}
	if n, _ := s.RecordFailure(ctx, "m2", t0); n != 2 {
		t.Errorf("m2 count after reopen = %d, want 2", n)
	}

	// Prune drops what is older than the cutoff and keeps the rest.
	if err := s.Skip(ctx, "new1", "handler_error", t0.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if _, err := s.RecordFailure(ctx, "new2", t0.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := s.PruneFailures(ctx, t0.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if _, ok, _ := s.Skipped(ctx, "m1"); ok {
		t.Error("old skip survived the prune")
	}
	if _, ok, _ := s.Skipped(ctx, "new1"); !ok {
		t.Error("new skip was pruned")
	}
	if n, _ := s.RecordFailure(ctx, "m2", t0.Add(time.Hour)); n != 1 {
		t.Errorf("old failure count survived the prune: %d", n)
	}
	if n, _ := s.RecordFailure(ctx, "new2", t0.Add(time.Hour)); n != 2 {
		t.Errorf("new failure count was pruned: %d", n)
	}
}

func TestMutedSendersAndSentToCache(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	s := open(t, path)
	t0 := time.Unix(1_800_000_000, 0)
	if m, err := s.Muted(ctx, "a@example.com"); m || err != nil {
		t.Fatalf("fresh store: muted=%v err=%v", m, err)
	}
	for range 2 { // muting twice is no error
		if err := s.MuteSender(ctx, "a@example.com", t0); err != nil {
			t.Fatal(err)
		}
	}
	if _, _, ok, err := s.SentTo(ctx, "b@example.com"); ok || err != nil {
		t.Fatalf("fresh store: cached=%v err=%v", ok, err)
	}
	if err := s.SetSentTo(ctx, "b@example.com", false, t0); err != nil {
		t.Fatal(err)
	}
	if err := s.SetSentTo(ctx, "b@example.com", true, t0.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	s.Close()

	// Both survive a restart.
	s = open(t, path)
	if m, err := s.Muted(ctx, "a@example.com"); !m || err != nil {
		t.Errorf("after reopen: muted=%v err=%v", m, err)
	}
	if m, _ := s.Muted(ctx, "b@example.com"); m {
		t.Error("an unmuted sender reads as muted")
	}
	wrote, at, ok, err := s.SentTo(ctx, "b@example.com")
	if !ok || err != nil || !wrote || !at.Equal(t0.Add(time.Hour)) {
		t.Errorf("SentTo = %v, %v, %v, %v; want the later answer", wrote, at, ok, err)
	}
}

// A database main's build made, at migration 6, with push claims, a returned
// snooze and feed.passed_at, migrates to the event order. Its claims keep the
// order of their clock readings, against each other and against the snooze's
// move; every event after the migration comes after all of them; and no claim
// is pruned until the feed finishes a poll begun after the migration.
func TestMigratesPushClaimsToTheEventOrder(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	at := time.Unix(1_800_000_000, 0)
	day := 24 * time.Hour
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range migrations[:6] {
		if _, err := db.ExecContext(ctx, m); err != nil {
			t.Fatal(err)
		}
	}
	for _, q := range []struct {
		sql  string
		args []any
	}{
		{"PRAGMA user_version = 6", nil},
		{"INSERT INTO kv (key, value) VALUES ('feed.passed_at', ?)", []any{strconv.FormatInt(at.Unix(), 10)}},
		{"INSERT INTO snoozes (thread_id, return_at, state, message_id, arrival, updated_at) VALUES ('t3', ?, 'returned', 'm3', 1, ?)",
			[]any{at.Add(-9 * day).Unix(), at.Add(-9 * day).Unix()}},
	} {
		if _, err := db.ExecContext(ctx, q.sql, q.args...); err != nil {
			t.Fatal(err)
		}
	}
	for _, c := range []struct {
		message, device, kind string
		at                    time.Time
	}{
		{"m1", "phone", "alert", at.Add(-10 * day)},   // passed by the feed
		{"m2", "phone", "alert", at.Add(time.Minute)}, // after the last finished poll
		{"m3", "phone", "alert", at.Add(-20 * day)},   // before t3's return
		{"m3", "pad", "alert", at.Add(-8 * day)},      // t3's return's
	} {
		if _, err := db.ExecContext(ctx,
			"INSERT INTO push_deliveries (message_id, device_id, kind, state, claimed_at) VALUES (?, ?, ?, 'sent', ?)",
			c.message, c.device, c.kind, c.at.Unix()); err != nil {
			t.Fatal(err)
		}
	}
	db.Close()

	s := open(t, path)
	if v, err := s.Version(ctx); err != nil || v != len(migrations) {
		t.Fatalf("version = %d, %v; want %d", v, err, len(migrations))
	}
	if v, _, err := s.Get(ctx, SeqKey); err != nil || v != strconv.FormatInt(at.Add(time.Minute).Unix(), 10) {
		t.Errorf("%s = %q, %v; want the latest clock reading among the rows", SeqKey, v, err)
	}
	// A claim made after the migration, at a clock reading before t3's
	// return, still comes after it.
	mustClaim(t, s, "m3", "watch", "alert", at.Add(-30*day))
	now := at.Add(40 * day)
	// feed.passed_at is from before the migration: nothing goes yet.
	must(t, s.PrunePushes(ctx, now.Add(-week)))
	for _, c := range []struct{ message, device string }{{"m1", "phone"}, {"m2", "phone"}, {"m3", "phone"}, {"m3", "pad"}, {"m3", "watch"}} {
		if !claimTaken(t, s, c.message, c.device, "alert", now) {
			t.Errorf("%s %s: pruned before a poll begun after the migration finished", c.message, c.device)
		}
	}
	must(t, s.SetFeedPassed(ctx, now))
	must(t, s.PrunePushes(ctx, now.Add(-week)))
	for _, c := range []struct {
		message, device string
		kept            bool
	}{{"m1", "phone", false}, {"m2", "phone", false}, {"m3", "phone", false}, {"m3", "pad", true}, {"m3", "watch", true}} {
		if got := claimTaken(t, s, c.message, c.device, "alert", now); got != c.kept {
			t.Errorf("%s %s: kept %v, want %v", c.message, c.device, got, c.kept)
		}
	}
}
