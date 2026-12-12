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

	s.MarkEmitted(ctx, "m1", day)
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

// A claim is pruned only once the feed has finished its message, however old.
func TestPrunePushesKeepsClaimsOfUnfinishedMessages(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	old := time.Unix(1_800_000_000, 0)
	later := old.Add(30 * 24 * time.Hour)
	for _, id := range []string{"retrying", "emitted", "skipped"} {
		s.ClaimDelivery(ctx, id, "phone", "alert", old)
	}
	s.MarkEmitted(ctx, "emitted", old)
	s.Skip(ctx, "skipped", "handler_error", old)
	if err := s.PrunePushes(ctx, later.Add(-7*24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]bool{"retrying": false, "emitted": true, "skipped": true} {
		if ok, _, _ := s.ClaimDelivery(ctx, id, "phone", "alert", later); ok != want {
			t.Errorf("%s: claimed again = %v, want %v", id, ok, want)
		}
	}
	// A message finished after the cutoff keeps its claim too.
	s.ClaimDelivery(ctx, "recent", "phone", "alert", old)
	s.MarkEmitted(ctx, "recent", later)
	s.PrunePushes(ctx, later.Add(-time.Hour))
	if ok, _, _ := s.ClaimDelivery(ctx, "recent", "phone", "alert", later); ok {
		t.Error("a claim for a message finished after the cutoff was pruned")
	}
}

// Forgetting a message's feed record forgets its claims in the same step.
func TestFeedPrunesTakeClaimsWithThem(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "pillar.db"))
	old := time.Unix(1_800_000_000, 0)
	for _, id := range []string{"emitted", "skipped"} {
		s.ClaimDelivery(ctx, id, "phone", "alert", old)
	}
	s.MarkEmitted(ctx, "emitted", old)
	s.Skip(ctx, "skipped", "handler_error", old)
	s.PruneEmitted(ctx, old.Add(time.Hour))
	s.PruneFailures(ctx, old.Add(time.Hour))
	for _, id := range []string{"emitted", "skipped"} {
		if ok, _, _ := s.ClaimDelivery(ctx, id, "phone", "alert", old); !ok {
			t.Errorf("%s: claim outlived the feed's record", id)
		}
	}
}
