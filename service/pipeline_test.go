package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/apns/apnstest"
	"github.com/ky1ejs/pillar/service/internal/config"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/server"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// TestPipelineVIPAlertsPromotionsDoNot runs the chain main wires, change feed
// to rules to APNs, against the fake Gmail and the fake APNs: a VIP's mail
// makes one time-sensitive alert, a Promotions mail none, both sync, and the
// notified list is exactly what APNs took.
func TestPipelineVIPAlertsPromotionsDoNot(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	vipFile := filepath.Join(dir, "vip.md")
	os.WriteFile(vipFile, []byte("- vip@example.com\n"), 0o600)
	st, err := store.Open(ctx, filepath.Join(dir, "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	device := strings.Repeat("5a", 32)
	st.PutDevice(ctx, store.Device{ID: "phone", Token: device, Env: "sandbox"}, time.Now())

	g := gmailtest.New(t)
	key, _ := apnstest.Key(t)
	fake := apnstest.New(t, &key.PublicKey)
	var logs bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&logs, nil))
	cfg := config.Config{VIPFile: vipFile, DigestLabel: config.DefaultDigestLabel, PollInterval: time.Second, FeedMaxAttempts: 5, APNsTopic: config.DefaultAPNsTopic}
	fd, rl, _ := newPipeline(g.GmailClient(), st, fake.Client(apns.NewSigner(key, apnstest.KeyID, apnstest.TeamID), cfg.APNsTopic), gmailtest.Tokens{}, cfg, log)

	if err := fd.Poll(ctx); err != nil { // the first poll only stores the history id
		t.Fatal(err)
	}
	g.Deliver(gmailtest.Message{ID: "vip1", LabelIDs: []string{"INBOX", "UNREAD"}, Headers: []gmail.Header{
		{Name: "From", Value: "Val Important <vip@example.com>"}, {Name: "Subject", Value: "Lunch on Thursday?"}}})
	g.Deliver(gmailtest.Message{ID: "promo1", LabelIDs: []string{"INBOX", "UNREAD", "CATEGORY_PROMOTIONS"}, Headers: []gmail.Header{
		{Name: "From", Value: "Shop <deals@shop.example.com>"}, {Name: "Subject", Value: "Winter sale ends tonight"}}})
	if err := fd.Poll(ctx); err != nil {
		t.Fatal(err)
	}

	alerts := fake.Accepted("alert")
	if len(alerts) != 1 {
		t.Fatalf("APNs took %d alerts, want 1", len(alerts))
	}
	var payload struct {
		APS struct {
			Level string `json:"interruption-level"`
		} `json:"aps"`
		MessageID string `json:"message_id"`
	}
	json.Unmarshal(alerts[0].Payload, &payload)
	if payload.MessageID != "vip1" || payload.APS.Level != "time-sensitive" || alerts[0].Device != device {
		t.Errorf("alert = %s to %s", alerts[0].Payload, alerts[0].Device)
	}
	if n := len(fake.Accepted("background")); n != 2 {
		t.Errorf("APNs took %d sync pushes, want one per message", n)
	}

	// FR-9: the weekly list, through its endpoint, equals what APNs took.
	h := server.New("dev", time.Now(), time.Now, server.WithPushes(st, rl, log))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/notified", nil))
	var list server.NotifiedList
	json.Unmarshal(rec.Body.Bytes(), &list)
	var listed []string
	for _, n := range list.Notified {
		listed = append(listed, n.MessageID+":"+n.Level+":"+n.Reason)
	}
	if !slices.Equal(listed, []string{"vip1:time_sensitive:vip"}) {
		t.Errorf("notified list = %v, want the one alert APNs took", listed)
	}
	for _, s := range []string{"vip@example.com", "Lunch", "Winter", device} {
		if strings.Contains(logs.String(), s) || strings.Contains(rec.Body.String(), s) {
			t.Errorf("logs or the list hold %q", s)
		}
	}
}

func TestBadAPNsKeyStopsStart(t *testing.T) {
	keyFile := filepath.Join(t.TempDir(), "AuthKey.p8")
	os.WriteFile(keyFile, []byte("not a key"), 0o600)
	env := map[string]string{
		"PILLAR_LISTEN_ADDR":   "127.0.0.1:0",
		"PILLAR_DB_PATH":       filepath.Join(t.TempDir(), "pillar.db"),
		"PILLAR_APNS_KEY_FILE": keyFile,
		"PILLAR_APNS_KEY_ID":   apnstest.KeyID,
		"PILLAR_APNS_TEAM_ID":  apnstest.TeamID,
	}
	err := run(context.Background(), func(k string) string { return env[k] }, &bytes.Buffer{}, func(net.Addr) { t.Error("started with a bad key") })
	if err == nil || strings.Contains(err.Error(), "not a key") {
		t.Errorf("err = %v, want a refusal that doesn't quote the file", err)
	}
}

func TestStartsWithAKey(t *testing.T) {
	_, p8 := apnstest.Key(t)
	keyFile := filepath.Join(t.TempDir(), "AuthKey.p8")
	os.WriteFile(keyFile, p8, 0o600)
	env := map[string]string{
		"PILLAR_LISTEN_ADDR":   "127.0.0.1:0",
		"PILLAR_DB_PATH":       filepath.Join(t.TempDir(), "pillar.db"),
		"PILLAR_APNS_KEY_FILE": keyFile,
		"PILLAR_APNS_KEY_ID":   apnstest.KeyID,
		"PILLAR_APNS_TEAM_ID":  apnstest.TeamID,
	}
	ctx, cancel := context.WithCancel(context.Background())
	var logs syncBuffer
	done := make(chan error, 1)
	go func() {
		done <- run(ctx, func(k string) string { return env[k] }, &logs, func(net.Addr) { cancel() })
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("run did not start and stop")
	}
	if strings.Contains(logs.String(), "pushes are off") || strings.Contains(logs.String(), "PRIVATE KEY") {
		t.Errorf("logs:\n%s", logs.String())
	}
}
