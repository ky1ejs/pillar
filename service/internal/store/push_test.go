package store

import (
	"context"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestDevices(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	now := time.Unix(1_800_000_000, 0)
	tokA, tokB := strings.Repeat("ab", 32), strings.Repeat("cd", 32)

	s.PutDevice(ctx, Device{"phone", tokA, "production"}, now)
	s.PutDevice(ctx, Device{"pad", tokB, "sandbox"}, now)
	// Re-registering an id replaces its token and environment.
	s.PutDevice(ctx, Device{"phone", tokA, "sandbox"}, now)
	got, err := s.Devices(ctx)
	if err != nil || !slices.Equal(got, []Device{{"pad", tokB, "sandbox"}, {"phone", tokA, "sandbox"}}) {
		t.Fatalf("devices = %v, %v", got, err)
	}
	// A token registered under a new id leaves the old one, so one phone is
	// one row.
	s.PutDevice(ctx, Device{"phone-reinstalled", tokA, "sandbox"}, now)
	if got, _ := s.Devices(ctx); len(got) != 2 || got[1].ID != "phone-reinstalled" {
		t.Errorf("after moving a token: %v", got)
	}
	// DropToken leaves a device whose token changed since.
	s.DropToken(ctx, "pad", tokA)
	if got, _ := s.Devices(ctx); len(got) != 2 {
		t.Errorf("DropToken removed a device holding another token: %v", got)
	}
	s.DropToken(ctx, "pad", tokB)
	s.DeleteDevice(ctx, "phone-reinstalled")
	s.DeleteDevice(ctx, "never-registered")
	if got, _ := s.Devices(ctx); len(got) != 0 {
		t.Errorf("devices left: %v", got)
	}
}

func TestDeliveriesAndNotified(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	day := time.Unix(1_800_000_000, 0)

	if ok, state, err := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); !ok || state != Claimed || err != nil {
		t.Fatalf("first claim = %v %q, %v", ok, state, err)
	}
	if ok, state, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); ok || state != Claimed {
		t.Errorf("a second claim = %v %q, want refused and claimed", ok, state)
	}
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "sync", day); !ok {
		t.Error("another kind of push was refused")
	}
	s.ReleaseDelivery(ctx, "m1", "phone", "alert")
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); !ok {
		t.Error("a released push could not be claimed again")
	}
	s.SettleDelivery(ctx, "m1", "phone", "alert", Sent)
	s.ReleaseDelivery(ctx, "m1", "phone", "alert") // a sent push is never released
	if ok, state, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); ok || state != Sent {
		t.Errorf("after MarkSent: claim = %v %q, want refused and sent", ok, state)
	}
	// A restart turns claims left unsent into unconfirmed, and leaves sent ones.
	ids, err := s.UnconfirmClaims(ctx)
	if err != nil || !slices.Equal(ids, []string{"m1"}) {
		t.Errorf("unconfirmed = %v, %v; want the m1 sync claim", ids, err)
	}
	if _, state, _ := s.ClaimDelivery(ctx, "m1", "phone", "sync", day); state != Unconfirmed {
		t.Errorf("sync state = %q, want unconfirmed", state)
	}
	if _, state, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); state != Sent {
		t.Errorf("alert state = %q, want sent", state)
	}

	s.RecordNotified(ctx, Notified{"m1", "time_sensitive", "vip", day})
	s.RecordNotified(ctx, Notified{"m1", "normal", "wrote_to", day.Add(time.Hour)}) // the first record stands
	s.RecordNotified(ctx, Notified{"m2", "normal", "wrote_to", day.Add(48 * time.Hour)})
	got, err := s.NotifiedSince(ctx, day)
	want := []Notified{{"m1", "time_sensitive", "vip", day.UTC()}, {"m2", "normal", "wrote_to", day.Add(48 * time.Hour).UTC()}}
	if err != nil || !slices.Equal(got, want) {
		t.Errorf("notified = %v, %v; want %v", got, err, want)
	}
	if got, _ := s.NotifiedSince(ctx, day.Add(time.Second)); len(got) != 1 || got[0].MessageID != "m2" {
		t.Errorf("since a second later = %v", got)
	}

	s.SetFeedPassed(ctx, day.Add(time.Hour))
	s.PrunePushes(ctx, day.Add(time.Hour))
	if got, _ := s.NotifiedSince(ctx, time.Time{}); len(got) != 1 || got[0].MessageID != "m2" {
		t.Errorf("after pruning = %v", got)
	}
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); !ok {
		t.Error("a pruned delivery was still claimed")
	}
}

func TestSettleAndUnknownFailures(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	now := time.Unix(1_800_000_000, 0)
	for _, state := range []string{Failed, Unconfirmed} {
		s.ClaimDelivery(ctx, "m-"+state, "phone", "alert", now)
		s.SettleDelivery(ctx, "m-"+state, "phone", "alert", state)
		s.ReleaseDelivery(ctx, "m-"+state, "phone", "alert") // a settled push is never released
		if ok, got, _ := s.ClaimDelivery(ctx, "m-"+state, "phone", "alert", now); ok || got != state {
			t.Errorf("after settling %s: claim = %v %q", state, ok, got)
		}
		s.SettleDelivery(ctx, "m-"+state, "phone", "alert", Sent) // only a claimed push settles
		if _, got, _ := s.ClaimDelivery(ctx, "m-"+state, "phone", "alert", now); got != state {
			t.Errorf("a %s push moved to %q", state, got)
		}
	}

	tok := strings.Repeat("ab", 32)
	s.PutDevice(ctx, Device{"phone", tok, "sandbox"}, now)
	for want := 1; want <= 3; want++ {
		if n, err := s.UnknownFailure(ctx, "phone"); n != want || err != nil {
			t.Fatalf("failure %d: n = %d, %v", want, n, err)
		}
	}
	s.DeviceDelivered(ctx, "phone")
	if n, _ := s.UnknownFailure(ctx, "phone"); n != 1 {
		t.Errorf("after a delivery the run is %d, want 1", n)
	}
	s.DisableDevice(ctx, "phone")
	if got, _ := s.Devices(ctx); len(got) != 0 {
		t.Errorf("a disabled device is listed: %v", got)
	}
	// Registering again enables it, with a fresh run.
	s.PutDevice(ctx, Device{"phone", tok, "sandbox"}, now)
	if got, _ := s.Devices(ctx); len(got) != 1 {
		t.Errorf("re-registering didn't enable the device: %v", got)
	}
	if n, _ := s.UnknownFailure(ctx, "phone"); n != 1 {
		t.Errorf("after re-registering the run is %d, want 1", n)
	}
	if n, err := s.UnknownFailure(ctx, "gone"); n != 0 || err != nil {
		t.Errorf("unknown device: %d, %v", n, err)
	}
}

// A claim older than the cutoff is pruned only once the change feed has
// finished a poll begun after it; until then it is kept however old.
func TestPrunePushesWaitsForTheFeedToPass(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	old := time.Unix(1_800_000_000, 0)
	later := old.Add(30 * 24 * time.Hour)
	cutoff := later.Add(-7 * 24 * time.Hour)
	claimed := func(id string) bool {
		t.Helper()
		ok, _, err := s.ClaimDelivery(ctx, id, "phone", "alert", later)
		if err != nil {
			t.Fatal(err)
		}
		if ok {
			s.ReleaseDelivery(ctx, id, "phone", "alert")
		}
		return !ok
	}
	s.ClaimDelivery(ctx, "m1", "phone", "alert", old)

	// No poll finished yet: kept.
	if err := s.PrunePushes(ctx, cutoff); err != nil {
		t.Fatal(err)
	}
	if !claimed("m1") {
		t.Fatal("a claim was pruned before the feed finished any poll")
	}
	// The last finished poll began in the claim's second, so the claim may
	// be of a message it hadn't listed yet: kept.
	s.SetFeedPassed(ctx, old)
	if s.PrunePushes(ctx, cutoff); !claimed("m1") {
		t.Fatal("a claim the feed has not passed was pruned")
	}
	// Passed, but newer than the cutoff: kept.
	s.SetFeedPassed(ctx, later)
	if s.PrunePushes(ctx, old); !claimed("m1") {
		t.Fatal("a claim newer than the cutoff was pruned")
	}
	// Passed and older than the cutoff: pruned.
	if s.PrunePushes(ctx, cutoff); claimed("m1") {
		t.Fatal("a claim the feed passed a month ago was kept")
	}
}

// The claims a snooze return makes are kept while it is still being alerted,
// however old; claims of the same message from before the return are not.
func TestPrunePushesKeepsAReturnStillBeingAlerted(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	day := time.Unix(1_800_000_000, 0)
	back := day.Add(time.Hour)
	later := back.Add(30 * 24 * time.Hour)
	s.PutSnooze(ctx, "t1", back, day)
	z, _, _ := s.GetSnooze(ctx, "t1")
	s.ClaimDelivery(ctx, "m1", "phone", "alert", day) // the feed's, before the return
	if ok, _, _ := s.ChooseReturn(ctx, z, []string{"m1"}, "m1", back); !ok {
		t.Fatal("ChooseReturn did not hold")
	}
	if ok, _ := s.AdvanceSnooze(ctx, z, SnoozeReturned, "m1", back); !ok {
		t.Fatal("AdvanceSnooze did not move")
	}
	s.ClaimDelivery(ctx, "m1", "pad", "alert", back)
	s.ClaimDelivery(ctx, "m1", "pad", "snooze:1", back)
	s.SetFeedPassed(ctx, later)
	s.PrunePushes(ctx, later.Add(-7*24*time.Hour))
	for _, c := range []struct {
		device, kind string
		kept         bool
	}{{"phone", "alert", false}, {"pad", "alert", true}, {"pad", "snooze:1", true}} {
		if ok, _, _ := s.ClaimDelivery(ctx, "m1", c.device, c.kind, later); ok == c.kept {
			t.Errorf("%s %s: kept %v, want %v", c.device, c.kind, !ok, c.kept)
		}
	}
	z.State = SnoozeReturned
	if ok, _ := s.AdvanceSnooze(ctx, z, SnoozeDone, "m1", later); !ok {
		t.Fatal("AdvanceSnooze to done did not move")
	}
	s.PrunePushes(ctx, later.Add(-7*24*time.Hour))
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "pad", "snooze:1", later); !ok {
		t.Error("a done return's claim was kept")
	}
}

// A wall clock set back after a poll finished leaves feed.passed_at ahead of
// the claims made since. Such a claim must still be kept while the feed may
// retry it, and must go once the clock has caught up and a later poll has
// finished.
func TestPrunePushesSurvivesAClockSetBack(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	t0 := time.Unix(1_800_000_000, 0)
	// A poll finished while the clock ran an hour ahead; then it was set back.
	if err := s.SetFeedPassed(ctx, t0.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if ok, _, err := s.ClaimDelivery(ctx, "m1", "phone", "alert", t0); err != nil || !ok {
		t.Fatalf("claim: %v, %v", ok, err)
	}
	// The feed is stuck on m1, so no poll finishes. A week and a day on:
	if err := s.PrunePushes(ctx, t0.Add(24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", t0.Add(8*24*time.Hour)); ok {
		t.Fatal("a claim the feed may still retry was pruned after the clock was set back")
	}
	// The feed finishes m1 and a later poll ends, past the old mark.
	if err := s.SetFeedPassed(ctx, t0.Add(8*24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := s.PrunePushes(ctx, t0.Add(24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", t0.Add(9*24*time.Hour)); !ok {
		t.Fatal("the claim was never pruned once the feed had passed it")
	}
}

// A snooze moves to returned while the clock runs fast and the clock is then
// set back. The claims its retried alert makes must not read as older than
// the return, or they are pruned while it still retries.
func TestPrunePushesKeepsAReturnClaimAfterAClockSetBack(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	real := time.Unix(1_800_000_000, 0)
	fast := real.Add(time.Hour)
	s.SetFeedPassed(ctx, real.Add(-time.Minute))
	s.PutSnooze(ctx, "t1", real, real.Add(-time.Hour))
	z, _, _ := s.GetSnooze(ctx, "t1")
	if ok, _, _ := s.ChooseReturn(ctx, z, []string{"m1"}, "m1", fast); !ok {
		t.Fatal("ChooseReturn did not hold")
	}
	if ok, _ := s.AdvanceSnooze(ctx, z, SnoozeReturned, "m1", fast); !ok {
		t.Fatal("AdvanceSnooze did not move")
	}
	// The clock is set back; the return's alert claims, then is retried.
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "snooze:1", real); !ok {
		t.Fatal("claim failed")
	}
	s.SetFeedPassed(ctx, real.Add(8*24*time.Hour))
	s.PrunePushes(ctx, real.Add(24*time.Hour))
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "snooze:1", real.Add(8*24*time.Hour)); ok {
		t.Fatal("a returned snooze's claim was pruned after a clock set back")
	}
}

// Documented behaviour for a clock set forward: a poll that finishes then
// stores a time ahead of the real one, and a prune with a cutoff read from
// the same clock can drop claims the feed has passed earlier than a week
// after they were made. Nothing retries them, so nothing is sent twice.
func TestPrunePushesAClockSetForwardPrunesPassedClaimsEarly(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	real := time.Unix(1_800_000_000, 0)
	s.SetFeedPassed(ctx, real.Add(-2*24*time.Hour))
	s.ClaimDelivery(ctx, "m1", "phone", "alert", real.Add(-24*time.Hour))
	s.SetFeedPassed(ctx, real.Add(30*24*time.Hour))
	s.PrunePushes(ctx, real.Add(23*24*time.Hour))
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", real); !ok {
		t.Fatal("expected the passed claim to be pruned under a forward step")
	}
}
