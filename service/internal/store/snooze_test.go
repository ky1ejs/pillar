package store

import (
	"context"
	"path/filepath"
	"testing"
	"time"
)

func TestSnoozes(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	now := time.Unix(1_800_000_000, 0).UTC()
	at := now.Add(time.Hour)

	if changed, err := s.PutSnooze(ctx, "t1", at, now); err != nil || !changed {
		t.Fatalf("put = %v, %v", changed, err)
	}
	// A repeat of the same thread and time is one snooze.
	if changed, _ := s.PutSnooze(ctx, "t1", at, now); changed {
		t.Error("a repeat changed the snooze")
	}
	s.PutSnooze(ctx, "t2", now.Add(-time.Minute), now)
	got, err := s.Snoozes(ctx)
	if err != nil || len(got) != 2 || got[0].ThreadID != "t2" || !got[1].ReturnAt.Equal(at) || got[1].State != SnoozePending {
		t.Fatalf("snoozes = %+v, %v; want soonest first, pending", got, err)
	}

	// Moves are conditional on the time and state read.
	z := got[1]
	if ok, _ := s.AdvanceSnooze(ctx, z, SnoozeSnoozed, "", now); !ok {
		t.Fatal("advance failed")
	}
	if ok, _ := s.AdvanceSnooze(ctx, z, SnoozeSnoozed, "", now); ok {
		t.Error("advanced from a state the row no longer holds")
	}
	// A new time replaces the old and starts over; the old snooze's moves
	// no longer apply.
	later := at.Add(time.Hour)
	if changed, _ := s.PutSnooze(ctx, "t1", later, now); !changed {
		t.Error("a new time changed nothing")
	}
	z.State = SnoozeSnoozed
	if ok, _ := s.AdvanceSnooze(ctx, z, SnoozeReturned, "m1", now); ok {
		t.Error("advanced a replaced snooze")
	}
	s.DropSnooze(ctx, z)
	if cur, ok, _ := s.GetSnooze(ctx, "t1"); !ok || !cur.ReturnAt.Equal(later) || cur.State != SnoozePending {
		t.Errorf("t1 = %+v, %v; want the new time, pending", cur, ok)
	}

	// A done snooze is not listed, absorbs a repeat, and is pruned after its
	// time.
	z2 := got[0]
	s.AdvanceSnooze(ctx, z2, SnoozeReturned, "m9", now)
	z2.State = SnoozeReturned
	s.AdvanceSnooze(ctx, z2, SnoozeDone, "m9", now)
	if changed, _ := s.PutSnooze(ctx, "t2", z2.ReturnAt, now); changed {
		t.Error("a repeat of a done snooze started it again")
	}
	if cur, ok, _ := s.GetSnooze(ctx, "t2"); !ok || cur.State != SnoozeDone || cur.MessageID != "m9" {
		t.Errorf("t2 = %+v, %v", cur, ok)
	}
	if got, _ := s.Snoozes(ctx); len(got) != 1 || got[0].ThreadID != "t1" {
		t.Errorf("snoozes = %+v, want t1 alone", got)
	}
	s.PruneSnoozes(ctx, now.Add(time.Second))
	if _, ok, _ := s.GetSnooze(ctx, "t2"); ok {
		t.Error("done snooze not pruned")
	}

	// A cancel records a cancel owed, for a snooze or for none; a snooze
	// after it, even at the same time, starts over; a drop needs the state
	// read.
	s.CancelSnooze(ctx, "t1", now)
	s.CancelSnooze(ctx, "t3", now)
	got, _ = s.Snoozes(ctx)
	if len(got) != 2 || got[0].State != SnoozeCancelled || got[1].State != SnoozeCancelled {
		t.Fatalf("after cancel: %+v", got)
	}
	cancelled, _, _ := s.GetSnooze(ctx, "t1")
	if changed, _ := s.PutSnooze(ctx, "t1", cancelled.ReturnAt, now); !changed {
		t.Error("a snooze after a cancel changed nothing")
	}
	s.DropSnooze(ctx, cancelled)
	if cur, ok, _ := s.GetSnooze(ctx, "t1"); !ok || cur.State != SnoozePending {
		t.Errorf("t1 = %+v, %v; want the new snooze kept", cur, ok)
	}
}

// ChooseReturn marks what the return brings back, saves its choice and
// whether the feed had handled that message, all only if the row held.
func TestChooseReturn(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	now := time.Unix(1_800_000_000, 0).UTC()
	s.PutSnooze(ctx, "t1", now, now)
	s.MarkEmitted(ctx, "old", now) // the feed handled it before
	z, _, _ := s.GetSnooze(ctx, "t1")

	stale := z
	stale.State = SnoozeSnoozed
	if moved, _, err := s.ChooseReturn(ctx, stale, []string{"m1"}, "m1", now); err != nil || moved {
		t.Fatalf("chose for a row that didn't hold: %v, %v", moved, err)
	}
	if done, _ := s.Emitted(ctx, "m1"); done {
		t.Error("marked although the row didn't hold")
	}
	if moved, arrival, _ := s.ChooseReturn(ctx, z, []string{"m1", "m2"}, "m2", now); !moved || !arrival {
		t.Errorf("moved %v, arrival %v; want the arrival taken over", moved, arrival)
	}
	if cur, _, _ := s.GetSnooze(ctx, "t1"); cur.MessageID != "m2" || !cur.Arrival || cur.State != SnoozePending {
		t.Errorf("row = %+v", cur)
	}
	for _, id := range []string{"m1", "m2"} {
		if done, _ := s.Emitted(ctx, id); !done {
			t.Errorf("%s not marked", id)
		}
	}
	if _, arrival, _ := s.ChooseReturn(ctx, z, []string{"old"}, "old", now); arrival {
		t.Error("a message the feed handled counted as an arrival")
	}
}
