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
	s.MarkSent(ctx, "m1", "phone", "alert")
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

	s.PrunePushes(ctx, day.Add(time.Hour))
	if got, _ := s.NotifiedSince(ctx, time.Time{}); len(got) != 1 || got[0].MessageID != "m2" {
		t.Errorf("after pruning = %v", got)
	}
	if ok, _, _ := s.ClaimDelivery(ctx, "m1", "phone", "alert", day); !ok {
		t.Error("a pruned delivery was still claimed")
	}
}
