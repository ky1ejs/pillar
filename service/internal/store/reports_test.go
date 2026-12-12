package store

import (
	"context"
	"errors"
	"path/filepath"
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
	_, _, err = s.AddReport(ctx, "a", []string{"png"}, at, task, func(int64) error { return errors.New("disk full") })
	if err == nil {
		t.Fatal("AddReport ignored a failed place")
	}
	if _, ok, _ := s.ReportByBuggerID(ctx, "a"); ok {
		t.Fatal("a report whose place failed was stored")
	}
	if n, dup, err := s.AddReport(ctx, "a", []string{"png", "heic"}, at, task, place); n != 1 || dup || err != nil {
		t.Fatalf("first = %d %v %v", n, dup, err)
	}
	if n, dup, err := s.AddReport(ctx, "a", nil, at, task, place); n != 1 || !dup || err != nil {
		t.Fatalf("repeat = %d %v %v", n, dup, err)
	}
	if n, _, _ := s.AddReport(ctx, "b", nil, at.Add(time.Minute), task, place); n != 2 {
		t.Fatalf("second = %d", n)
	}
	if len(placed) != 2 {
		t.Errorf("place called %d times, want 2", len(placed))
	}
	r, ok, err := s.Report(ctx, 1)
	if !ok || err != nil || string(r.Task) != `{"n":1}` || len(r.Screenshots) != 2 || r.State != ReportPending {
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
	if err := s.ReserveReportNumbers(ctx, 0); err != nil { // nothing to reserve
		t.Fatal(err)
	}
	if err := s.ReserveReportNumbers(ctx, 9); err != nil { // a fresh database
		t.Fatal(err)
	}
	if n, _, _ := s.AddReport(ctx, "a", nil, at, task, place); n != 10 {
		t.Fatalf("first number = %d, want 10", n)
	}
	if err := s.ReserveReportNumbers(ctx, 4); err != nil { // never goes back
		t.Fatal(err)
	}
	if n, _, _ := s.AddReport(ctx, "b", nil, at, task, place); n != 11 {
		t.Fatalf("second number = %d, want 11", n)
	}
}
