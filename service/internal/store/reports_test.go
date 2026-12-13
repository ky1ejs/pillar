package store

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestAddReportNumbersAndRollsBack(t *testing.T) {
	ctx := context.Background()
	s, err := Open(ctx, filepath.Join(t.TempDir(), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	at := time.Unix(1_800_000_000, 0)
	task := func(n int64) ([]byte, error) { return []byte(`{"n":` + string(rune('0'+n)) + `}`), nil }
	placed := []int64{}
	place := func(n int64) error { placed = append(placed, n); return nil }

	// A failed place stores nothing, and its number is used again.
	_, _, err = s.AddReport(ctx, NewReport{BuggerID: "a", Screenshots: []Screenshot{{"1.png", "aa"}}}, at, task, func(int64) error { return errors.New("disk full") })
	if err == nil {
		t.Fatal("AddReport ignored a failed place")
	}
	if _, ok, _ := s.ReportByBuggerID(ctx, "a"); ok {
		t.Fatal("a report whose place failed was stored")
	}
	if n, dup, err := s.AddReport(ctx, NewReport{BuggerID: "a", Screenshots: []Screenshot{{"1.png", "aa"}, {"2.jpg", "bb"}}, Boundary: "pillar-b"}, at, task, place); n != 1 || dup || err != nil {
		t.Fatalf("first = %d %v %v", n, dup, err)
	}
	if n, dup, err := s.AddReport(ctx, NewReport{BuggerID: "a"}, at, task, place); n != 1 || !dup || err != nil {
		t.Fatalf("repeat = %d %v %v", n, dup, err)
	}
	if n, _, _ := s.AddReport(ctx, NewReport{BuggerID: "b"}, at.Add(time.Minute), task, place); n != 2 {
		t.Fatalf("second = %d", n)
	}
	if len(placed) != 2 {
		t.Errorf("place called %d times, want 2", len(placed))
	}
	r, ok, err := s.Report(ctx, 1)
	if !ok || err != nil || string(r.Task) != `{"n":1}` || len(r.Screenshots) != 2 || r.State != ReportPending ||
		r.Boundary != "pillar-b" || len(r.Attach) != 2 || r.Attach[1] != (Screenshot{"2.jpg", "bb"}) ||
		r.Screenshots[1] != "jpg" {
		t.Fatalf("report 1 = %+v %v %v", r, ok, err)
	}

	// Due, attempted, settled.
	if due, _ := s.DueReports(ctx, at); len(due) != 1 || due[0].Number != 1 {
		t.Fatalf("due at the start = %v", due)
	}
	if a, err := s.StartReportAttempt(ctx, 1, at.Add(time.Second)); a != 1 || err != nil {
		t.Fatalf("attempt = %d %v", a, err)
	}
	// The first try's time stays put on later tries.
	if a, _ := s.StartReportAttempt(ctx, 1, at.Add(time.Hour)); a != 2 {
		t.Fatalf("second attempt = %d", a)
	}
	if r, _, _ := s.Report(ctx, 1); !r.FirstTried.Equal(at.Add(time.Second)) {
		t.Errorf("first tried = %v", r.FirstTried)
	}
	if r, _, _ := s.Report(ctx, 2); !r.FirstTried.IsZero() {
		t.Errorf("untried report's first try = %v", r.FirstTried)
	}
	s.SettleReport(ctx, 1, ReportPending, "", at.Add(time.Hour))
	if next, ok, _ := s.NextReportAt(ctx); !ok || !next.Equal(at.Add(time.Minute)) {
		t.Errorf("next = %v %v", next, ok)
	}
	s.SettleReport(ctx, 2, ReportSent, "BUG-2", at)
	// A settled report is never settled again.
	s.SettleReport(ctx, 2, ReportPending, "", at)
	if r, _, _ := s.Report(ctx, 2); r.State != ReportSent || r.OrcaTask != "BUG-2" {
		t.Errorf("report 2 = %+v", r)
	}
	if next, ok, _ := s.NextReportAt(ctx); !ok || !next.Equal(at.Add(time.Hour)) {
		t.Errorf("next = %v %v", next, ok)
	}
}

func TestReserveReportNumbers(t *testing.T) {
	ctx := context.Background()
	s, err := Open(ctx, filepath.Join(t.TempDir(), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	at := time.Unix(1_800_000_000, 0)
	task := func(int64) ([]byte, error) { return []byte("{}"), nil }
	place := func(int64) error { return nil }
	if got, err := s.ReserveReportNumbers(ctx, 0); err != nil || got != 0 { // nothing to reserve
		t.Fatal(got, err)
	}
	if got, err := s.ReserveReportNumbers(ctx, 9); err != nil || got != 9 { // a fresh database
		t.Fatal(got, err)
	}
	if n, _, _ := s.AddReport(ctx, NewReport{BuggerID: "a"}, at, task, place); n != 10 {
		t.Fatalf("first number = %d, want 10", n)
	}
	if got, err := s.ReserveReportNumbers(ctx, 4); err != nil || got != 10 { // never goes back
		t.Fatal(got, err)
	}
	if n, _, _ := s.AddReport(ctx, NewReport{BuggerID: "b"}, at, task, place); n != 11 {
		t.Fatalf("second number = %d, want 11", n)
	}
}

// A database a build before migration 8 made keeps its reports: each gets a
// boundary, attaches nothing yet, and the never-tried pending ones with
// screenshots are listed for the reports package to decide.
func TestMigrationFromSevenKeepsReports(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "pillar.db")
	old, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range migrations[:7] {
		if _, err := old.Exec(m); err != nil {
			t.Fatal(err)
		}
	}
	// As the build before wrote them: an untried report with screenshots, one
	// tried in a way Orca may have recorded (its 7 days started), a sent one,
	// one with none, and one tried only under a wrong key (its start taken
	// back), which Orca never recorded.
	if _, err := old.Exec(`PRAGMA user_version = 7;
		INSERT INTO reports (bugger_id, received_at, screenshots, task, orca_state, next_at, attempts, first_tried_at) VALUES
		('a', 1, 'png,heic', x'7b7d', 'pending', 1, 0, 0),
		('b', 1, 'jpg', x'7b7d', 'pending', 1, 2, 5),
		('c', 1, 'png', x'7b7d', 'sent', 1, 1, 5),
		('d', 1, '', x'7b7d', 'pending', 1, 0, 0),
		('e', 1, 'png', x'7b7d', 'pending', 1, 3, 0)`); err != nil {
		t.Fatal(err)
	}
	old.Close()

	s, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if v, _ := s.Version(ctx); v != len(migrations) {
		t.Fatalf("version %d", v)
	}
	seen := map[string]bool{}
	for n := int64(1); n <= 5; n++ {
		r, ok, err := s.Report(ctx, n)
		if !ok || err != nil || len(r.Attach) != 0 || !strings.HasPrefix(r.Boundary, "pillar-") || len(r.Boundary) != 39 ||
			seen[r.Boundary] {
			t.Fatalf("report %d = %+v %v %v", n, r, ok, err)
		}
		seen[r.Boundary] = true
	}
	undecided, err := s.UndecidedReports(ctx)
	if err != nil || len(undecided) != 2 || undecided[0].Number != 1 || undecided[1].Number != 5 ||
		strings.Join(undecided[0].Screenshots, ",") != "png,heic" {
		t.Fatalf("undecided = %+v %v", undecided, err)
	}
	// Deciding replaces the body and the list; a tried report can't be.
	if ok, err := s.AttachToReport(ctx, 1, []byte(`{"x":1}`), []Screenshot{{"1.png", "aa"}}); !ok || err != nil {
		t.Fatalf("attach = %v %v", ok, err)
	}
	if ok, _ := s.AttachToReport(ctx, 2, []byte(`{"x":1}`), nil); ok {
		t.Error("a report whose key Orca may have recorded was changed")
	}
	if ok, err := s.AttachToReport(ctx, 5, []byte(`{"x":5}`), []Screenshot{{"1.png", "ee"}}); !ok || err != nil {
		t.Errorf("a report tried only under a wrong key wasn't decided: %v %v", ok, err)
	}
	r, _, _ := s.Report(ctx, 1)
	if string(r.Task) != `{"x":1}` || strings.Join(r.Screenshots, ",") != "png" || len(r.Attach) != 1 {
		t.Errorf("decided report = %+v", r)
	}
	if undecided, _ := s.UndecidedReports(ctx); len(undecided) != 0 {
		t.Errorf("still undecided: %+v", undecided)
	}
	// Deciding to send none decides it too.
	if _, err := s.db.Exec("UPDATE reports SET attach = '', screenshots = 'heic' WHERE number = 1"); err != nil {
		t.Fatal(err)
	}
	s.AttachToReport(ctx, 1, []byte(`{}`), nil)
	if undecided, _ := s.UndecidedReports(ctx); len(undecided) != 0 {
		t.Errorf("a report decided to send none is still undecided: %+v", undecided)
	}
}
