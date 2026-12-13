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

// mainDB is a database as main's build leaves it: migrated to 6, with
// feed.passed_at (if passed is non-zero), the given snoozes and sent claims.
type mainDB struct {
	passed  time.Time
	snoozes []mainSnooze
	claims  []mainClaim
}

type mainSnooze struct {
	thread, message, state string
	at                     time.Time // updated_at
}

type mainClaim struct {
	message, device, kind string
	at                    time.Time
}

func (m mainDB) open(t *testing.T) *Store {
	t.Helper()
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.ExecContext(ctx, q, args...); err != nil {
			t.Fatal(err)
		}
	}
	for _, q := range migrations[:6] {
		exec(q)
	}
	exec("PRAGMA user_version = 6")
	if !m.passed.IsZero() {
		exec("INSERT INTO kv (key, value) VALUES ('feed.passed_at', ?)", strconv.FormatInt(m.passed.Unix(), 10))
	}
	for _, z := range m.snoozes {
		exec("INSERT INTO snoozes (thread_id, return_at, state, message_id, arrival, updated_at) VALUES (?, ?, ?, ?, 1, ?)",
			z.thread, z.at.Unix(), z.state, z.message, z.at.Unix())
	}
	for _, c := range m.claims {
		exec("INSERT INTO push_deliveries (message_id, device_id, kind, state, claimed_at) VALUES (?, ?, ?, 'sent', ?)",
			c.message, c.device, c.kind, c.at.Unix())
	}
	db.Close()
	s := open(t, path)
	if v, err := s.Version(ctx); err != nil || v != len(migrations) {
		t.Fatalf("version = %d, %v; want %d", v, err, len(migrations))
	}
	return s
}

// The review's case: main leaves a database whose feed has passed an
// arrival alert 10 days old, with a snooze for that message about to
// return. After the upgrade, before any new poll finishes, the return moves
// to returned and prunes: the old alert goes, so the return alerts, as on
// main.
func TestMigratedPassedAlertDoesNotSilenceAReturn(t *testing.T) {
	ctx := context.Background()
	now := time.Now().Truncate(time.Second)
	day := 24 * time.Hour
	s := mainDB{
		passed:  now.Add(-time.Hour),
		snoozes: []mainSnooze{{"t1", "m1", SnoozeSnoozed, now.Add(-2 * day)}},
		claims:  []mainClaim{{"m1", "phone", "alert", now.Add(-10 * day)}},
	}.open(t)
	z, _, err := s.GetSnooze(ctx, "t1")
	must(t, err)
	if ok, err := s.AdvanceSnooze(ctx, z, SnoozeReturned, "m1", now); err != nil || !ok {
		t.Fatalf("AdvanceSnooze: %v, %v", ok, err)
	}
	must(t, s.PrunePushes(ctx, now.Add(-week)))
	if claimTaken(t, s, "m1", "phone", "alert", now) {
		t.Error("an arrival alert the feed passed 10 days ago silences the return after the upgrade")
	}
}

// Each state a database made by main can be in at the upgrade, and what the
// first prune after it does, before the feed finishes any new poll; then
// what the prune after the first new poll does.
func TestMigratedDatabaseFirstPrune(t *testing.T) {
	ctx := context.Background()
	now := time.Now().Truncate(time.Second)
	day := 24 * time.Hour
	type want struct {
		message string
		first   bool // kept by the first prune
		polled  bool // kept by the prune after a new poll
	}
	for _, c := range []struct {
		name string
		db   mainDB
		want []want
	}{
		{
			// No poll ever finished: as on main, nothing goes yet.
			name: "no feed.passed_at",
			db:   mainDB{claims: []mainClaim{{"old", "phone", "alert", now.Add(-10 * day)}}},
			want: []want{{"old", true, false}},
		},
		{
			// As on main: a claim older than the last finished poll and 7
			// days goes; one made since, which the feed may be retrying, stays
			// however old, until a new poll finishes.
			name: "feed.passed_at in the past",
			db: mainDB{passed: now.Add(-9 * day), claims: []mainClaim{
				{"passed", "phone", "alert", now.Add(-10 * day)},
				{"retried", "phone", "alert", now.Add(-8 * day)},
				{"recent", "phone", "alert", now.Add(-time.Hour)},
			}},
			want: []want{{"passed", false, false}, {"retried", true, false}, {"recent", true, true}},
		},
		{
			// The clock was set back after a poll: claims older and newer than
			// the clock are kept until a new poll finishes, since any may be
			// one the feed is retrying; then those over 7 days old go.
			name: "feed.passed_at ahead of the clock",
			db: mainDB{passed: now.Add(time.Hour), claims: []mainClaim{
				{"older", "phone", "alert", now.Add(-10 * day)},
				{"retried", "phone", "alert", now.Add(-8 * day)},
				{"recent", "phone", "alert", now.Add(-time.Hour)},
			}},
			want: []want{{"older", true, false}, {"retried", true, false}, {"recent", true, true}},
		},
		{
			// Snoozes: only one in returned that moved at or before a claim
			// keeps it, as on main; a claim made before the return, and claims
			// of messages whose snooze is in any other state, go.
			name: "snoozes in each state",
			db: mainDB{passed: now.Add(-time.Hour),
				snoozes: []mainSnooze{
					{"t1", "returned-before", SnoozeReturned, now.Add(-11 * day)},
					{"t2", "returned-after", SnoozeReturned, now.Add(-9 * day)},
					{"t3", "pending", SnoozePending, now.Add(-11 * day)},
					{"t4", "snoozed", SnoozeSnoozed, now.Add(-11 * day)},
					{"t5", "done", SnoozeDone, now.Add(-11 * day)},
					{"t6", "cancelled", SnoozeCancelled, now.Add(-11 * day)},
				},
				claims: []mainClaim{
					{"returned-before", "phone", "alert", now.Add(-10 * day)},
					{"returned-after", "phone", "alert", now.Add(-10 * day)},
					{"pending", "phone", "alert", now.Add(-10 * day)},
					{"snoozed", "phone", "alert", now.Add(-10 * day)},
					{"done", "phone", "alert", now.Add(-10 * day)},
					{"cancelled", "phone", "alert", now.Add(-10 * day)},
				}},
			want: []want{{"returned-before", true, true}, {"returned-after", false, false},
				{"pending", false, false}, {"snoozed", false, false}, {"done", false, false}, {"cancelled", false, false}},
		},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := c.db.open(t)
			// A claim made after the upgrade, at a clock reading as old as
			// any row from before, waits for a new poll.
			mustClaim(t, s, "after", "phone", "alert", now.Add(-10*day))
			must(t, s.PrunePushes(ctx, now.Add(-week)))
			want := append(c.want, want{"after", true, false})
			for _, w := range want {
				if got := claimTaken(t, s, w.message, "phone", "alert", now); got != w.first {
					t.Errorf("first prune: %s kept %v, want %v", w.message, got, w.first)
				}
			}
			must(t, s.SetFeedPassed(ctx, now))
			must(t, s.PrunePushes(ctx, now.Add(-week)))
			for _, w := range want {
				if got := claimTaken(t, s, w.message, "phone", "alert", now); got != w.polled {
					t.Errorf("after a new poll: %s kept %v, want %v", w.message, got, w.polled)
				}
			}
		})
	}
}

// The event order starts at the highest clock reading among the rows and
// feed.passed_at.
func TestMigratedEventOrderStartsAtTheLatestReading(t *testing.T) {
	ctx := context.Background()
	now := time.Now().Truncate(time.Second)
	s := mainDB{passed: now.Add(time.Hour),
		snoozes: []mainSnooze{{"t1", "m1", SnoozeReturned, now.Add(-time.Hour)}},
		claims:  []mainClaim{{"m1", "phone", "alert", now.Add(time.Minute)}}}.open(t)
	if v, _, err := s.Get(ctx, SeqKey); err != nil || v != strconv.FormatInt(now.Add(time.Hour).Unix(), 10) {
		t.Errorf("%s = %q, %v; want feed.passed_at's reading", SeqKey, v, err)
	}
}

// Main's database in this task's faulty state, with the clock caught up by
// the upgrade: a poll finished while the clock ran an hour fast, the clock
// was set back, and the feed claimed for a message it is still retrying. By
// the upgrade the clock reads past feed.passed_at, so the stale mark can't be
// told from a true one: it becomes feed.passed_seq, the retried claim reads
// as before it, and it is pruned at 7 days with no poll finished, as main
// would. A claim made after the upgrade is not exposed: it waits for a new
// poll.
func TestMigratedStaleMarkTheClockOvertookPrunesARetriedClaimAsMain(t *testing.T) {
	ctx := context.Background()
	now := time.Now().Truncate(time.Second)
	day := 24 * time.Hour
	stepped := now.Add(-8 * day) // when the clock was set back
	s := mainDB{
		passed: stepped.Add(time.Hour),
		claims: []mainClaim{{"retried", "phone", "alert", stepped.Add(10 * time.Minute)}},
	}.open(t)
	// The feed is still stuck on the message: polls begin, none finishes.
	for range 3 {
		if _, err := s.BeginFeedPass(ctx, now); err != nil {
			t.Fatal(err)
		}
	}
	mustClaim(t, s, "after", "phone", "alert", stepped.Add(10*time.Minute))
	must(t, s.PrunePushes(ctx, now.Add(-week)))
	if claimTaken(t, s, "retried", "phone", "alert", now) {
		t.Error("kept a claim made before the upgrade under a stale mark the clock overtook; main prunes it, and so should the migration")
	}
	if !claimTaken(t, s, "after", "phone", "alert", now) {
		t.Error("a claim made after the upgrade was pruned before a new poll finished")
	}
}

// A state a database made by main can be in that the upgrade does not make
// safe, and that docs/decisions/0030 lists as unsupported. Main's clock ran an
// hour fast when a snooze moved to returned (updated_at is that fast reading);
// the clock was then set back, and the return's alert claimed a device at a
// reading earlier than the snooze's. The alert keeps failing in passing, so
// the return is retried past 7 days. After the upgrade, the claim's number is
// below the snooze's, so condition 3 does not keep it, and the first prune
// takes it: the retry alerts that device again, as it would have on main.
func TestMigratedReturnedSnoozeClaimedAfterAStepBackIsPrunedAsOnMain(t *testing.T) {
	ctx := context.Background()
	now := time.Now().Truncate(time.Second)
	day := 24 * time.Hour
	stepped := now.Add(-8 * day)
	s := mainDB{
		passed:  now.Add(-time.Hour),
		snoozes: []mainSnooze{{"t1", "m1", SnoozeReturned, stepped.Add(time.Hour)}},
		claims:  []mainClaim{{"m1", "phone", "snooze:1", stepped.Add(10 * time.Minute)}},
	}.open(t)
	must(t, s.PrunePushes(ctx, now.Add(-week)))
	if claimTaken(t, s, "m1", "phone", "snooze:1", now) {
		t.Error("the claim was kept: the upgrade now covers this state, so update decision 0030 and the docs")
	}
}
