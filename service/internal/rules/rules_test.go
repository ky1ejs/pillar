package rules

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Fixture people, all made up. me@example.com is the account.
const (
	me      = "me@example.com"
	vip     = "vip@example.com"
	friend  = "friend@example.com"
	ccd     = "copied@example.com"
	bccd    = "hidden@example.com"
	unknown = "stranger@example.com"
	noreply = "no-reply@accounts.example.com"
)

const vipFile = `# VIPs

People whose mail always breaks through. Prose lines like this are passed over.

- vip@example.com
* @partner.example.com
+ VIP2@Example.com
- not an address
`

type harness struct {
	t     *testing.T
	gmail *gmailtest.Server
	store *store.Store
	logs  *bytes.Buffer
	rules *Rules
	now   time.Time
	n     int
	db    string // the store's file
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	ctx := context.Background()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "vip.md"), []byte(vipFile), 0o600); err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(ctx, filepath.Join(dir, "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	h := &harness{t: t, gmail: gmailtest.New(t), store: st, logs: &bytes.Buffer{}, now: time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC), db: filepath.Join(dir, "pillar.db")}
	log := slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	h.rules = &Rules{
		Gmail: h.gmail.GmailClient(),
		Store: st,
		VIP:   NewVIPList(filepath.Join(dir, "vip.md"), log),
		Log:   log,
		now:   func() time.Time { return h.now },
	}
	if _, err := h.rules.Gmail.CreateLabel(ctx, "Digest"); err != nil {
		t.Fatal(err)
	}
	// Mail the account sent: to friend, copying ccd and blind-copying bccd,
	// in a thread of its own.
	h.gmail.Deliver(gmailtest.Message{ID: "sent1", ThreadID: "tsent", LabelIDs: []string{"SENT"}, Headers: []gmail.Header{
		{Name: "From", Value: me}, {Name: "To", Value: "Friend <" + friend + ">"},
		{Name: "Cc", Value: ccd}, {Name: "Bcc", Value: bccd}, {Name: "Subject", Value: "Plans"},
	}, Body: "a body the service must never read"})
	// A thread the account wrote in: a stranger's mail, then the account's reply.
	h.gmail.Deliver(gmailtest.Message{ID: "w1", ThreadID: "w1", LabelIDs: []string{"INBOX"}, Headers: []gmail.Header{{Name: "From", Value: "orga@example.com"}}})
	h.gmail.Deliver(gmailtest.Message{ID: "w2", ThreadID: "w1", LabelIDs: []string{"SENT"}, Headers: []gmail.Header{{Name: "From", Value: me}, {Name: "To", Value: "orga@example.com"}}})
	// A thread the account never wrote in.
	h.gmail.Deliver(gmailtest.Message{ID: "q1", ThreadID: "q1", LabelIDs: []string{"INBOX"}, Headers: []gmail.Header{{Name: "From", Value: unknown}}})
	return h
}

// message delivers a fixture to the fake and reads it back as the change
// feed hands it on: metadata with the feed's headers only.
func (h *harness) message(from, subject, thread string, labels ...string) gmail.Message {
	h.t.Helper()
	return h.messageWith(from, subject, thread, nil, labels...)
}

// messageWith is message with extra headers, such as List-Id.
func (h *harness) messageWith(from, subject, thread string, extra []gmail.Header, labels ...string) gmail.Message {
	h.t.Helper()
	h.n++
	id := "m" + strings.Repeat("x", h.n)
	if thread == "" {
		thread = id
	}
	headers := append([]gmail.Header{{Name: "From", Value: from}, {Name: "To", Value: me}, {Name: "Subject", Value: subject}}, extra...)
	h.gmail.Deliver(gmailtest.Message{ID: id, ThreadID: thread, LabelIDs: append([]string{"INBOX"}, labels...),
		Headers: headers,
		Snippet: "a snippet the service must never read", Body: "a body the service must never read"})
	m, err := h.rules.Gmail.Metadata(context.Background(), id, feed.Headers...)
	if err != nil {
		h.t.Fatal(err)
	}
	return m
}

func (h *harness) decide(m gmail.Message) Decision {
	h.t.Helper()
	d, err := h.rules.Decide(context.Background(), m)
	if err != nil {
		h.t.Fatalf("decide: %v", err)
	}
	return d
}

func (h *harness) searches() int {
	n := 0
	for _, c := range h.gmail.Calls() {
		if c.Method == "GET" && strings.HasSuffix(c.Path, "/messages") {
			n++
		}
	}
	return n
}

func TestRules(t *testing.T) {
	type msg struct {
		from, subject, thread string
		labels                []string
	}
	cases := []struct {
		name  string
		muted []string
		msg   msg
		want  Decision
	}{
		// FR-1: only mail the rules pass notifies.
		{"FR-1 Promotions from an unknown sender is silent", nil,
			msg{unknown, "20% off this weekend", "", []string{"CATEGORY_PROMOTIONS"}}, Decision{Silent, ReasonBulkCategory}},
		{"FR-1 mail no rule matches is silent", nil,
			msg{"Stranger <" + unknown + ">", "Hello", "", nil}, Decision{Silent, ReasonNoRule}},
		{"FR-1 a From with no plain address matches no sender rule", nil,
			msg{"undisclosed-recipients:;", "Hello", "", nil}, Decision{Silent, ReasonNoRule}},

		// FR-2, DR rule 1: VIPs and threads the account wrote in are time-sensitive.
		{"FR-2 a VIP address is time-sensitive", nil,
			msg{"A Vip <" + vip + ">", "Call me", "", nil}, Decision{TimeSensitive, ReasonVIP}},
		{"FR-2 VIP addresses match without regard to case", nil,
			msg{"VIP2@EXAMPLE.COM", "Call me", "", nil}, Decision{TimeSensitive, ReasonVIP}},
		{"FR-2 a VIP @domain covers its subdomains", nil,
			msg{"someone@mail.partner.example.com", "Contract", "", nil}, Decision{TimeSensitive, ReasonVIP}},
		{"FR-2 a VIP outranks rule 3's categories", nil,
			msg{vip, "Our newsletter", "", []string{"CATEGORY_PROMOTIONS"}}, Decision{TimeSensitive, ReasonVIP}},
		{"FR-2 a new message in a thread the account wrote in is time-sensitive", nil,
			msg{"orga@example.com", "Re: Plans", "w1", nil}, Decision{TimeSensitive, ReasonThreadReply}},
		{"FR-2 a thread reply outranks rule 3's categories", nil,
			msg{"orga@example.com", "Re: Plans", "w1", []string{"CATEGORY_UPDATES"}}, Decision{TimeSensitive, ReasonThreadReply}},
		{"FR-2 a thread the account never wrote in is not a reason", nil,
			msg{"other@example.com", "Re: Hello", "q1", nil}, Decision{Silent, ReasonNoRule}},

		// FR-3, DR rule 2: senders the account has written to notify at normal level.
		{"FR-3 a sender the account wrote to notifies", nil,
			msg{"Friend <" + friend + ">", "Dinner?", "", nil}, Decision{Normal, ReasonWroteTo}},
		{"FR-3 a sender the account copied notifies", nil,
			msg{ccd, "Dinner?", "", nil}, Decision{Normal, ReasonWroteTo}},
		{"FR-3 a sender the account blind-copied notifies", nil,
			msg{bccd, "Dinner?", "", nil}, Decision{Normal, ReasonWroteTo}},
		{"FR-3 rule 2 outranks rule 3's categories", nil,
			msg{friend, "Our shop's sale", "", []string{"CATEGORY_PROMOTIONS"}}, Decision{Normal, ReasonWroteTo}},

		// D7: Gmail's IMPORTANT label is no signal.
		{"D7 IMPORTANT from an unknown sender is silent", nil,
			msg{unknown, "Hello", "", []string{"IMPORTANT"}}, Decision{Silent, ReasonNoRule}},
		{"D7 IMPORTANT Promotions mail is silent", nil,
			msg{unknown, "Deals", "", []string{"IMPORTANT", "CATEGORY_PROMOTIONS"}}, Decision{Silent, ReasonBulkCategory}},

		// FR-4, DR rule 3: bulk mail is silent, but for sign-in codes and bookings.
		{"FR-4 Social is silent", nil,
			msg{unknown, "You have a new follower", "", []string{"CATEGORY_SOCIAL"}}, Decision{Silent, ReasonBulkCategory}},
		{"FR-4 Forums is silent", nil,
			msg{unknown, "[group] New topic", "", []string{"CATEGORY_FORUMS"}}, Decision{Silent, ReasonBulkCategory}},
		{"FR-4 Updates is silent", nil,
			msg{unknown, "Your statement is ready", "", []string{"CATEGORY_UPDATES"}}, Decision{Silent, ReasonBulkCategory}},
		{"FR-4 a no-reply sender is silent", nil,
			msg{"Shop <noreply@shop.example.com>", "We miss you", "", nil}, Decision{Silent, ReasonNoReply}},
		{"FR-4 a do-not-reply sender is silent", nil,
			msg{"do_not_reply-billing@shop.example.com", "Receipt", "", nil}, Decision{Silent, ReasonNoReply}},
		{"FR-4 a sign-in code from a no-reply sender notifies", nil,
			msg{"Example Accounts <" + noreply + ">", "Your verification code", "", nil}, Decision{Normal, ReasonSignInCode}},
		{"FR-4 a sign-in code in Updates notifies", nil,
			msg{noreply, "482913 is your Example login code", "", []string{"CATEGORY_UPDATES"}}, Decision{Normal, ReasonSignInCode}},
		{"FR-4 a booking from a no-reply sender notifies", nil,
			msg{"noreply@trains.example.com", "Booking confirmed: London to Leeds", "", nil}, Decision{Normal, ReasonBooking}},
		{"FR-4 a booking in Promotions notifies", nil,
			msg{"reservations@hotel.example.com", "Confirmation of your stay", "", []string{"CATEGORY_PROMOTIONS"}}, Decision{Normal, ReasonBooking}},
		{"FR-4 a booking-flavoured promotion stays silent", nil,
			msg{"deals@travel.example.com", "Complete your booking and save 20%", "", []string{"CATEGORY_PROMOTIONS"}}, Decision{Silent, ReasonBulkCategory}},

		// D6: digest mail is ignored.
		{"D6 mail carrying the Digest label is ignored", nil,
			msg{unknown, "Weekly roundup", "", []string{"Label_9"}}, Decision{Silent, ReasonDigest}},
		{"D6 the Digest label outranks a VIP", nil,
			msg{vip, "Weekly roundup", "", []string{"Label_9"}}, Decision{Silent, ReasonDigest}},

		// FR-8: nothing overrides mute.
		{"FR-8 a muted VIP is silent", []string{vip},
			msg{vip, "Call me", "", nil}, Decision{Silent, ReasonMuted}},
		{"FR-8 a muted sender the account wrote to is silent", []string{"Friend <" + friend + ">"},
			msg{friend, "Dinner?", "", nil}, Decision{Silent, ReasonMuted}},
		{"FR-8 a muted sender's reply in a thread the account wrote in is silent", []string{"ORGA@example.com"},
			msg{"orga@example.com", "Re: Plans", "w1", nil}, Decision{Silent, ReasonMuted}},
		{"FR-8 a muted sender's sign-in code is silent", []string{noreply},
			msg{noreply, "Your verification code", "", nil}, Decision{Silent, ReasonMuted}},
		{"FR-8 muting one sender leaves others alone", []string{unknown},
			msg{vip, "Call me", "", nil}, Decision{TimeSensitive, ReasonVIP}},

		{"mail the account sent itself is silent", nil,
			msg{me, "Note to self", "", []string{"SENT"}}, Decision{Silent, ReasonOwnMail}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			h := newHarness(t)
			for _, s := range c.muted {
				if err := h.rules.MuteSender(context.Background(), s); err != nil {
					t.Fatal(err)
				}
			}
			labels := slices.Clone(c.msg.labels)
			// The fake numbers user labels; resolve the digest label's id.
			for i, l := range labels {
				if l == "Label_9" {
					labels[i] = h.digestID()
				}
			}
			m := h.message(c.msg.from, c.msg.subject, c.msg.thread, labels...)
			if got := h.decide(m); got != c.want {
				t.Errorf("decision = %+v, want %+v", got, c.want)
			}
			for _, call := range h.gmail.Calls() {
				if strings.Contains(call.Query, "format=full") || strings.Contains(call.Query, "format=raw") {
					t.Errorf("asked Gmail for a body: %s %s?%s", call.Method, call.Path, call.Query)
				}
			}
		})
	}
}

func (h *harness) digestID() string {
	labels, err := h.rules.Gmail.Labels(context.Background())
	if err != nil {
		h.t.Fatal(err)
	}
	for _, l := range labels {
		if l.Name == "Digest" {
			return l.ID
		}
	}
	h.t.Fatal("no Digest label")
	return ""
}

func TestD6DigestLabelNameIsConfigurable(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	l, err := h.rules.Gmail.CreateLabel(ctx, "Bulk reading")
	if err != nil {
		t.Fatal(err)
	}
	h.rules.DigestLabel = "bulk reading"
	if got := h.decide(h.message(vip, "Roundup", "", l.ID)); got != (Decision{Silent, ReasonDigest}) {
		t.Errorf("mail with the configured label: %+v, want digest", got)
	}
	// The default label is no longer the digest label.
	if got := h.decide(h.message(vip, "Roundup", "", h.digestID())); got != (Decision{TimeSensitive, ReasonVIP}) {
		t.Errorf("mail with the default label: %+v, want vip", got)
	}
}

func TestD6DigestLabelIsLookedUpHourly(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	h.rules.DigestLabel = "Later digest"
	h.decide(h.message(unknown, "Hi", ""))
	l, err := h.rules.Gmail.CreateLabel(ctx, "Later digest")
	if err != nil {
		t.Fatal(err)
	}
	if got := h.decide(h.message(unknown, "Hi", "", l.ID)); got.Reason == ReasonDigest {
		t.Errorf("a label made within the hour took effect before the next lookup")
	}
	h.now = h.now.Add(labelFor)
	if got := h.decide(h.message(unknown, "Hi", "", l.ID)); got.Reason != ReasonDigest {
		t.Errorf("after an hour: %+v, want digest", got)
	}
}

func TestFR3WroteToIsCachedInTheStore(t *testing.T) {
	h := newHarness(t)
	if got := h.decide(h.message(friend, "Hi", "")); got.Reason != ReasonWroteTo {
		t.Fatalf("got %+v", got)
	}
	if got := h.decide(h.message(unknown, "Hi", "")); got.Reason != ReasonNoRule {
		t.Fatalf("got %+v", got)
	}
	if n := h.searches(); n != 2 {
		t.Fatalf("searches = %d, want 2", n)
	}

	// A new Rules over the same store, as after a restart, asks Gmail nothing.
	h.rules = &Rules{Gmail: h.rules.Gmail, Store: h.store, VIP: h.rules.VIP, Log: h.rules.Log, now: h.rules.now}
	h.decide(h.message(friend, "Hi", ""))
	h.decide(h.message(unknown, "Hi", ""))
	if n := h.searches(); n != 2 {
		t.Fatalf("searches after restart = %d, want 2", n)
	}

	// The account writes to the stranger. A "no" is asked again after a day.
	h.gmail.Deliver(gmailtest.Message{ID: "sent2", LabelIDs: []string{"SENT"}, Headers: []gmail.Header{{Name: "To", Value: unknown}}})
	h.now = h.now.Add(notWroteToFor - time.Minute)
	if got := h.decide(h.message(unknown, "Hi", "")); got.Reason != ReasonNoRule {
		t.Errorf("within a day: %+v, want the cached no", got)
	}
	h.now = h.now.Add(time.Minute)
	if got := h.decide(h.message(unknown, "Hi", "")); got.Reason != ReasonWroteTo {
		t.Errorf("after a day: %+v, want wrote_to", got)
	}
	// A "yes" stands for 30 days.
	before := h.searches()
	h.now = h.now.Add(wroteToFor - time.Hour)
	h.decide(h.message(friend, "Hi", ""))
	if h.searches() != before+1 {
		// friend's yes was cached at the start, over 30 days ago by now.
		t.Errorf("an expired yes was not asked again")
	}
	h.now = h.now.Add(wroteToFor - time.Hour)
	h.decide(h.message(friend, "Hi", ""))
	if h.searches() != before+1 {
		t.Errorf("a cached yes was asked again within 30 days")
	}
}

func TestThreadStarterAsksGmailNoThread(t *testing.T) {
	h := newHarness(t)
	h.decide(h.message(unknown, "Hi", ""))
	for _, c := range h.gmail.Calls() {
		if strings.Contains(c.Path, "/threads/") {
			t.Errorf("a thread's first message fetched its thread: %s", c.Path)
		}
	}
}

func TestMuteSenderNeedsAnAddress(t *testing.T) {
	h := newHarness(t)
	for _, from := range []string{"", "not an address", "undisclosed-recipients:;"} {
		if err := h.rules.MuteSender(context.Background(), from); err == nil {
			t.Errorf("MuteSender(%q) succeeded", from)
		}
	}
}

// An address outside plainAddrRe, such as one with an apostrophe, can still be
// a VIP and be muted; it is only never put into a search.
func TestFR8AddressOutsideTheSearchPatternCanBeListedAndMuted(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	const pat = "Pat O'Brien <pat.o'brien@example.com>"
	if err := os.WriteFile(h.rules.VIP.path, []byte("- pat.o'brien@example.com\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := h.decide(h.message(pat, "Hi", "")); got != (Decision{TimeSensitive, ReasonVIP}) {
		t.Errorf("listed: %+v, want vip", got)
	}
	if err := os.WriteFile(h.rules.VIP.path, []byte("- someone@example.com\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := h.decide(h.message(pat, "Your verification code", "")); got != (Decision{Normal, ReasonSignInCode}) {
		t.Errorf("unlisted: %+v, want sign_in_code", got)
	}
	if n := h.searches(); n != 0 {
		t.Errorf("searched Gmail %d times for an address outside plainAddrRe", n)
	}
	if err := h.rules.MuteSender(ctx, pat); err != nil {
		t.Fatal(err)
	}
	if got := h.decide(h.message(pat, "Your verification code", "")); got != (Decision{Silent, ReasonMuted}) {
		t.Errorf("muted: %+v, want muted", got)
	}
}

// The feed hands each new message to Handle, which logs one decision per
// message with its id, level and reason code, and no mail content.
func TestHandleLogsOnlyIDAndReason(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	fd := &feed.Feed{Gmail: h.rules.Gmail, Store: h.store, Handle: h.rules.Handle, Log: h.rules.Log}
	if err := fd.Poll(ctx); err != nil { // stores the current history id
		t.Fatal(err)
	}
	h.message("A Vip <"+vip+">", "Secret subject words", "")
	h.message(noreply, "Your verification code", "", "CATEGORY_UPDATES")
	h.message(unknown, "Huge sale", "", "CATEGORY_PROMOTIONS")
	h.logs.Reset()
	if err := fd.Poll(ctx); err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, line := range strings.Split(strings.TrimSpace(h.logs.String()), "\n") {
		var e map[string]any
		if err := json.Unmarshal([]byte(line), &e); err != nil {
			t.Fatalf("bad log line %q: %v", line, err)
		}
		if e["msg"] != "notification decision" {
			continue
		}
		keys := slices.Sorted(maps.Keys(e))
		if want := []string{"level", "message_id", "msg", "notify", "reason", "time"}; !slices.Equal(keys, want) {
			t.Errorf("decision log keys = %v, want %v", keys, want)
		}
		got = append(got, e["notify"].(string)+"/"+e["reason"].(string))
	}
	want := []string{"time_sensitive/vip", "normal/sign_in_code", "silent/bulk_category"}
	if !slices.Equal(got, want) {
		t.Errorf("decisions = %v, want %v", got, want)
	}
	for _, s := range []string{"vip@", "example.com", "Secret", "verification", "sale", "snippet", "body"} {
		if strings.Contains(h.logs.String(), s) {
			t.Errorf("logs hold %q: %s", s, h.logs)
		}
	}
}

func TestExceptionDetection(t *testing.T) {
	cases := []struct {
		subject string
		want    Reason // "" for neither
	}{
		// Sign-in codes.
		{"Your verification code", ReasonSignInCode},
		{"Your Example sign-in code", ReasonSignInCode},
		{"Your login code for Example", ReasonSignInCode},
		{"Log-in code: 381920", ReasonSignInCode},
		{"Security code for your account", ReasonSignInCode},
		{"Your one-time passcode", ReasonSignInCode},
		{"Your code is 482913", ReasonSignInCode},
		{"Your Example code: 482913", ReasonSignInCode},
		{"Your passcode is 4829", ReasonSignInCode},
		{"Your one-time password", ReasonSignInCode},
		{"Two-factor code", ReasonSignInCode},
		{"Your OTP for Example Bank", ReasonSignInCode},
		{"482913 is your Example code", ReasonSignInCode},
		{"482913 is your Example verification code", ReasonSignInCode},
		// Bookings.
		{"Booking confirmed: London to Leeds", ReasonBooking},
		{"Your booking confirmation", ReasonBooking},
		{"Reservation confirmation #A1B2C3", ReasonBooking},
		{"Booking reference ABC123", ReasonBooking},
		{"Confirmation of your stay at Hotel Example", ReasonBooking},
		{"Confirmed: your table for two", ReasonBooking},
		{"Your flight is confirmed", ReasonBooking},
		{"Your boarding pass for EX123", ReasonBooking},
		{"Your e-tickets", ReasonBooking},
		{"Your itinerary for Friday", ReasonBooking},
		{"Your trip itinerary", ReasonBooking},
		// Neither.
		{"Book now and save", ""},
		{"Complete your booking and save 20%", ""},
		{"Codes for 20% off", ""},
		{"Use code SAVE20 at checkout", ""},
		{"Your weekly summary", ""},
		{"Hotels near you from £40", ""},
		{"Topic: login trouble", ""},
		{"Plan your itinerary: 30% off flights", ""},
		{"Your trip is confirmed - add a car for less", ""},
		{"Change your passcode settings", ""},
		{"Your discount code is 2024", ""},
		{"Your booking is confirmed: save 10% on your next stay", ""},
	}
	for _, c := range cases {
		if got, _ := exception(c.subject); got != c.want {
			t.Errorf("%q: got %q, want %q", c.subject, got, c.want)
		}
	}
}

// corpusRow is one row of the subject corpus.
type corpusRow struct {
	subject, from, label string
	want                 Decision
}

// subjectCorpus returns the corpus rows and the known-misjudgement rows. Both
// TestSubjectCorpus and TestDocsExamples read them.
func subjectCorpus() (rows, known []corpusRow) {
	const (
		plain   = "Example <alerts@example.com>"
		noRepl  = "Example <noreply@example.com>"
		promos  = "CATEGORY_PROMOTIONS"
		updates = "CATEGORY_UPDATES"
	)
	code := Decision{Normal, ReasonSignInCode}
	book := Decision{Normal, ReasonBooking}
	quiet := Decision{Silent, ReasonNoRule}
	quietNoReply := Decision{Silent, ReasonNoReply}
	quietBulk := Decision{Silent, ReasonBulkCategory}
	rows = []corpusRow{
		// Sign-in codes, purpose phrases: a purpose word, then code, passcode,
		// PIN, password or link. Never vetoed.
		{"Your verification code", noRepl, "", code},
		{"Your verification code", noRepl, updates, code},
		{"Your verification code", plain, promos, code},
		{"Your security code", noRepl, "", code},
		{"Your Example sign-in code", plain, "", code},
		{"[Example] Your sign in code", noRepl, "", code},
		{"Your login code for Example", noRepl, "", code},
		{"Log-in code: 381920", noRepl, "", code},
		{"Your access code", noRepl, "", code},
		{"Your one-time passcode", noRepl, "", code},
		{"Here's your one-time code", noRepl, "", code},
		{"Your one-time password", noRepl, "", code},
		{"Example Bank: one time passcode", noRepl, "", code},
		{"Your single-use code", noRepl, "", code},
		{"Your Example authorization code", noRepl, "", code},
		{"Your Example authorisation code", noRepl, "", code},
		{"Your temporary password", noRepl, "", code},
		{"Your 2FA code", noRepl, "", code},
		{"Your MFA code for Example Cloud", noRepl, "", code},
		{"Your two-factor code", noRepl, "", code},
		{"Your Example 2-step verification code", noRepl, "", code},
		{"Example account recovery code", noRepl, "", code},
		{"Your Example security PIN", noRepl, "", code},
		{"OTP 482913", noRepl, "", code},
		{"482913 is your Example login code", noRepl, updates, code},
		{"G-482913 is your Example verification code", noRepl, "", code},
		{"Use 482913 to sign in to Example", noRepl, "", code},
		// Links: a sign-in or magic link opens the same door as a code.
		{"Your Example sign-in link", noRepl, "", code},
		{"Your magic link for Example", noRepl, updates, code},
		{"Log in link for Example", noRepl, "", code},
		{"Your password reset link", noRepl, "", code},
		{"Link your account to Example", plain, "", quiet},
		{"Share this link with friends", plain, promos, quietBulk},
		// Brand names that hold an offer or veto word: a purpose phrase still
		// counts.
		{"Your Example Deals verification code", noRepl, "", code},
		{"Your Example Offers login code", noRepl, "", code},
		{"SaveMore Example security code", noRepl, "", code},
		{"Save Example sign-in code: 482913", noRepl, "", code},
		{"Your Example Rewards verification code", noRepl, "", code},
		{"Your Example Delivery verification code", noRepl, "", code},

		// Sign-in codes, bare forms: digits with code or passcode, at the start
		// or after "your", or digits then "is your".
		{"482913 is your code", noRepl, "", code},
		{"123-456 is your Example verification code", noRepl, "", code},
		{"123 456 is your code", noRepl, "", code},
		{"482-913 is your Example code", noRepl, "", code},
		{"Your code is 482913", noRepl, "", code},
		{"Your code is 123-456", noRepl, "", code},
		{"Your code: 482 913", noRepl, "", code},
		{"Your Example code: 482913", noRepl, "", code},
		{"Example code: 482913", noRepl, "", code},
		{"Code: 48291357", noRepl, "", code},
		{"Your passcode is 4829", noRepl, "", code},
		{"Your Example account code is 482913", noRepl, "", code},
		{"Your Example membership code is 4829", noRepl, "", code},
		{"Your Example confirmation code: 482913", noRepl, "", code},
		// Sign-in codes, purpose after the code: code or passcode, optionally
		// "below", to or for, then a sign-in word.
		{"Your code to sign in to Example: 482913", noRepl, "", code},
		{"Use this code to verify your Example account", noRepl, "", code},
		{"Your Example code for signing in", noRepl, "", code},
		{"Here's your code to log in", noRepl, "", code},
		{"Your passcode for logging in to Example", noRepl, "", code},
		{"Your code to authenticate with Example", noRepl, "", code},
		{"Your code to sign-in to Example", noRepl, updates, code},
		{"Your code for logging into Example", noRepl, "", code},
		{"Your Example code for verification", noRepl, "", code},
		{"Use the code below to sign in", noRepl, "", code},
		{"Your code for authentication: 482913", noRepl, "", code},
		{"Use this code to confirm your email", noRepl, "", code},
		{"Enter 482913 to sign into Example", noRepl, "", code},
		{"Enter 482913 to confirm your Example account", noRepl, "", code},
		// It has the bare code's vetoes: veto words before code or after the
		// sign-in word, and offer words.
		{"Your order code for verification", noRepl, "", quietNoReply},
		{"Your order code to verify delivery", noRepl, "", quietNoReply},
		{"Use this code to verify your order", noRepl, "", quietNoReply},
		{"Your tracking code for verifying your parcel", noRepl, "", quietNoReply},
		{"Your pickup code to verify collection", noRepl, "", quietNoReply},
		{"Your gift card code to log in to the store", plain, "", quiet},
		{"Use this code to verify your booking", noRepl, "", quietNoReply},
		{"Use this code to sign in and save 20%", plain, promos, quietBulk},
		{"Your Example code below", noRepl, "", quietNoReply},
		{"Enter 4829 to confirm your delivery", noRepl, "", quietNoReply},
		{"Use this code to confirm your order", noRepl, "", quietNoReply},
		// A word is a run of characters between spaces, so punctuation inside
		// a brand doesn't break the window.
		{"Your Example.com code is 482913", noRepl, "", code},
		{"482913 is your Example.com code", noRepl, "", code},
		{"Your A&B code is 482913", noRepl, "", code},
		{"Your Example login: code 482913", noRepl, "", code},
		{"Example-2 code: 482913", noRepl, "", code},
		{"Your O'Example code is 482913", noRepl, "", code},
		{"Your Example (UK) code is 482913", noRepl, "", code},
		{"Your code:482913", noRepl, "", code},
		// The veto looks at every word before code, with punctuation stripped.
		{"Your parcel is ready: your code is 4829", noRepl, "", quietNoReply},
		{"Order 1234 ready for pickup: your code is 4829", noRepl, "", quietNoReply},
		{"Gift card: your code is 1234", plain, "", quiet},
		{"Parcel: 4829 is your code", noRepl, "", quietNoReply},
		// After the sign-in word, punctuation stuck to it is not a word.
		{"Here's your code for signing in, from the Delivery team", noRepl, "", quietNoReply},
		{"Use this code to verify. Example Order team", noRepl, "", quietNoReply},
		{"Your code to sign in (Example Pickup)", noRepl, "", quietNoReply},
		// Bare codes the veto words drop: shopping and money.
		{"Your order code 12345678", plain, "", quiet},
		{"Your order code is 12345678", plain, "", quiet},
		{"Your Example order code is 12345678", noRepl, "", quietNoReply},
		// A veto word may be a possessive or a plural, or sit between the digits
		// and code in the second form.
		{"Your parcel's code is 4829", noRepl, "", quietNoReply},
		{"Your orders: code 482913", noRepl, "", quietNoReply},
		{"482913 is your Example order code", noRepl, "", quietNoReply},
		{"Order confirmation code 48213", noRepl, "", quietNoReply},
		{"Your order confirmation code ABC123", noRepl, "", quietNoReply},
		{"Your gift card code 1234", plain, "", quiet},
		{"Your gift card code is 12345678", plain, "", quiet},
		{"Your promo code is 123456", plain, promos, quietBulk},
		{"Your discount code is 2024", plain, promos, quietBulk},
		{"Your referral code is 482913", plain, "", quiet},
		// Post and handover.
		{"Your tracking code 12345678", noRepl, "", quietNoReply},
		{"Your Delivery code: 482913", noRepl, "", quietNoReply},
		{"Your pickup code is 4829", noRepl, "", quietNoReply},
		{"Your locker code: 4829", noRepl, "", quietNoReply},
		{"Your collection code is 482913", noRepl, "", quietNoReply},
		{"Your package code is 4829", noRepl, "", quietNoReply},
		{"Your return code: 482913 for order 1234", noRepl, "", quietNoReply},
		{"Your Zip code 94107 delivery update", plain, "", quiet},
		{"Your post code is 94107", plain, "", quiet},
		// Places and things.
		{"Your door code is 4829", noRepl, "", quietNoReply},
		{"Your Example Wi-Fi code is 48291357", noRepl, "", quietNoReply},
		// The offer veto drops a bare code too.
		{"Use code 4829 for 10% off", plain, promos, quietBulk},
		{"Use code SAVE20 at checkout", plain, promos, quietBulk},
		{"Codes for 20% off", plain, promos, quietBulk},
		// A PIN or password counts only after a purpose word.
		{"Your gift card PIN is 1234", plain, "", quiet},
		{"Your parcel PIN is 4829", noRepl, "", quietNoReply},
		{"Locker PIN: 482913", noRepl, "", quietNoReply},
		// No code phrase at all.
		{"Change your passcode settings", plain, "", quiet},
		{"Topic: login trouble", plain, "", quiet},
		{"New sign-in to your Example account", noRepl, "", quietNoReply},
		{"Your Example Rewards balance is 4829 points", plain, promos, quietBulk},
		{"Your 2025 year in review", plain, promos, quietBulk},

		// Bookings: a booking noun with a state word next to it.
		{"Booking confirmed: London to Leeds", noRepl, "", book},
		{"Your flight is confirmed", noRepl, "", book},
		{"Your hotel booking confirmation", plain, promos, book},
		{"Reservation confirmation #A1B2C3", noRepl, "", book},
		{"Appointment confirmation: Dr Example", noRepl, "", book},
		{"Appointment reminder: Dr Example, Friday 9:00", noRepl, "", book},
		{"Your flight confirmation code ABC123", noRepl, "", book},
		{"Booking number: AB1234", noRepl, "", book},
		{"Booking number: 4XK9PQ", noRepl, "", book},
		{"Reservation number #ABC12D", noRepl, "", book},
		{"Your reservation number is 4XK9PQ", noRepl, "", book},
		{"Your flight's been cancelled", noRepl, "", book},
		{"Your trip’s been confirmed", noRepl, "", book},
		{"Your hotel's reservation number: 7QXK", noRepl, "", book},
		{"Flight EX123 is delayed", noRepl, "", book},
		{"Flight EX-123 is delayed", noRepl, "", book},
		{"Booking number: 4XK-9PQ", noRepl, "", book},
		{"Your Example.com booking has changed", noRepl, "", book},
		{"Your reservations are confirmed", noRepl, "", book},
		{"Your flights have changed", noRepl, "", book},
		{"Cancelled: your flight to Paris", noRepl, "", book},
		{"Delayed: your train to Leeds", noRepl, "", book},
		{"Rescheduled: your appointment with Dr Example", noRepl, "", book},
		{"Rescheduled - your appointment with Dr Example", noRepl, "", book},
		{"Reminder - your table tonight", noRepl, "", book},
		{"Confirmation: Your Example tickets", noRepl, "", book},
		{"Your train to Leeds is delayed", noRepl, "", book},
		{"Your Example Air flight EX123 has been cancelled", noRepl, "", book},
		{"Flight change: EX123 now departs at 9:40", noRepl, "", book},
		// A comma or full stop stuck to the noun.
		{"Your flight, EX123, is delayed", noRepl, "", book},
		{"Your booking, ref EX123, is confirmed", noRepl, "", book},
		{"Your hotel, Example Inn, is confirmed", noRepl, "", book},
		// A hyphen before an offer word joins it to the word before, so it is
		// not the edge of an offer word.
		{"Your pre-sale booking is confirmed", noRepl, "", book},
		{"Your non-discounted fare: booking confirmed", noRepl, "", book},
		// A hyphen after an offer word ends it: the veto holds.
		{"Your booking is confirmed - sale-priced upgrades inside", noRepl, "", quietNoReply},
		{"Your trip is confirmed - deals-of-the-week inside", noRepl, "", quietNoReply},
		// Offer words joined by hyphens: an allowed prefix (pre, non, re) does
		// not hide the next offer word, and joins an offer word to its own tail.
		{"Your booking is confirmed - pre-sale-offers inside", noRepl, "", quietNoReply},
		{"Your booking is confirmed - re-sale-deals inside", noRepl, "", quietNoReply},
		{"Your booking is confirmed - non-offer-sale inside", noRepl, "", quietNoReply},
		{"Your booking is confirmed - deals-pre-sale inside", noRepl, "", quietNoReply},
		{"Your booking is confirmed - non-deals-of-the-week inside", noRepl, "", book},
		{"Your booking is confirmed - re-offer-of-the-week inside", noRepl, "", book},
		// An offer word after any other hyphen still vetoes.
		{"Your booking is confirmed - claim your e-voucher", noRepl, "", quietNoReply},
		{"Your booking is confirmed: e-coupon inside", noRepl, "", quietNoReply},
		{"Your booking is confirmed - flash-sale now on", noRepl, "", quietNoReply},
		{"Your trip is confirmed - see today's hot-deals", noRepl, "", quietNoReply},
		{"Your flight is confirmed - mega-discount on hotels", noRepl, "", quietNoReply},
		{"Your booking is confirmed - last-minute-deals inside", noRepl, "", quietNoReply},
		{"Your booking is confirmed - super-flash-sale now on", noRepl, "", quietNoReply},
		{"Your booking is confirmed - 10%-discount inside", noRepl, "", quietNoReply},
		{"Your re-booking is confirmed", noRepl, "", book},
		{"Pre-booking confirmed for Friday", noRepl, "", book},
		// Spellings of the fixed phrases.
		{"Checkin now open", noRepl, "", book},
		{"Your eticket is ready", noRepl, "", book},
		// "your", a booking noun, up to four words, a state word.
		{"Your reservation at Example Bistro is confirmed", noRepl, "", book},
		{"Your table for Friday is confirmed", noRepl, "", book},
		{"Your car rental is confirmed", noRepl, "", book},
		{"Your appointment is confirmed", noRepl, "", book},
		{"Your appointment has changed", noRepl, "", book},
		{"Your itinerary has changed", noRepl, "", book},
		{"Your booking has changed", noRepl, "", book},
		{"Your reservation has been rescheduled", noRepl, "", book},
		{"Your tickets for Example Fest are confirmed", noRepl, "", book},
		{"Your ticket is confirmed", noRepl, "", book},
		{"Your hotel reservation is confirmed - free cancellation until Friday", noRepl, "", book},
		// A state word, then "your" and a booking noun; "your upcoming".
		{"Confirmation of your stay at Hotel Example", plain, promos, book},
		{"Confirmed: your table for two", plain, "", book},
		{"Reminder: your appointment on Friday", noRepl, "", book},
		{"Your upcoming trip to Lisbon", noRepl, "", book},
		// Fixed phrases: tickets, boarding passes, itineraries, check-in.
		{"Your train tickets", noRepl, "", book},
		{"Your event tickets", noRepl, "", book},
		{"Your e-tickets", noRepl, "", book},
		{"Your Example Rail e-ticket", noRepl, "", book},
		{"Your boarding pass for EX123", noRepl, updates, book},
		{"Your itinerary for Friday", plain, "", book},
		{"Check in now for your flight to Paris", noRepl, "", book},
		{"Your stay at Example Inn: check-in is open", noRepl, "", book},
		{"Online check-in now open for EX123", noRepl, "", book},
		{"Skip the queue with online check-in", plain, promos, quietBulk},
		{"E-tickets available for Example Fest", plain, promos, quietBulk},
		{"Check-in now open: Example Air EX12", noRepl, "", book},
		{"Check in is open for EX12", noRepl, "", book},
		// "save" in a confirmation that is not an offer.
		{"Your booking is confirmed - save time and check in online", noRepl, "", book},
		{"Your reservation is confirmed. Save the date!", noRepl, "", book},
		{"Your booking is confirmed - check in online and save time", noRepl, "", book},
		{"Booking confirmed: how to save time at the airport", noRepl, "", book},
		{"Your reservation is confirmed - add it to your calendar to save the date", noRepl, "", book},
		{"Your tickets are confirmed - tap to save them to your wallet", noRepl, "", book},
		{"Save time: your booking is confirmed", noRepl, "", book},
		{"Your trip is confirmed and saved", noRepl, "", book},
		// A booking noun with no state word next to it, or none at all.
		{"Your booking could be cheaper", plain, promos, quietBulk},
		{"Book now and save", plain, promos, quietBulk},
		{"Complete your booking and save 20%", plain, promos, quietBulk},
		{"Get your tickets before they sell out", plain, promos, quietBulk},
		{"Your ticket to summer savings", plain, promos, quietBulk},
		{"Your ticket #48213 has been updated", noRepl, updates, quietBulk},
		{"Your support ticket has been updated", noRepl, "", quietNoReply},
		{"Train strike dates confirmed", plain, updates, quietBulk},
		{"Stay tuned for the confirmed lineup", plain, promos, quietBulk},
		{"Flight times confirmed for winter schedule", plain, updates, quietBulk},
		{"Hotel opening confirmed for spring", plain, promos, quietBulk},
		{"Reservation number lookup made easy", plain, promos, quietBulk},
		{"Free booking changes on every fare", plain, promos, quietBulk},
		{"Flight changes made easy", plain, promos, quietBulk},
		{"Booking changes: free on every fare", plain, promos, quietBulk},
		{"Order 4829 is confirmed", noRepl, "", quietNoReply},
		{"Your Example subscription is confirmed", noRepl, "", quietNoReply},
		{"Your Example order has shipped", noRepl, "", quietNoReply},
		{"Save the date for our launch", plain, "", quiet},
		{"Save time with Example", plain, "", quiet},
		{"Confirm your subscription", noRepl, "", quietNoReply},
		{"Your weekly summary", plain, "", quiet},
		// The offer veto.
		{"Your trip is confirmed - add a car for less", noRepl, "", quietNoReply},
		{"Your flight is confirmed - add a room", noRepl, "", quietNoReply},
		{"Your booking is confirmed: save 10% on your next stay", noRepl, "", quietNoReply},
		{"Your reservation is confirmed - £20 off your next stay", noRepl, "", quietNoReply},
		{"Your reservation is confirmed - £20.50 off your next stay", noRepl, "", quietNoReply},
		{"Your booking is confirmed - $1,000.00 off your next stay", noRepl, "", quietNoReply},
		{"Your booking is confirmed - add a car to save…", noRepl, "", quietNoReply},
		{"Your booking is confirmed - and save!", noRepl, "", quietNoReply},
		{"Your trip is confirmed - book a hotel and save", noRepl, "", quietNoReply},
		{"Your booking is confirmed - and save on your next stay", noRepl, "", quietNoReply},
		{"Your flight is confirmed: add a car to save big", noRepl, "", quietNoReply},
		{"Your stay is confirmed - stay longer to save more", noRepl, "", quietNoReply},
		{"Your booking is confirmed - want to save?", noRepl, "", quietNoReply},
		{"Your booking is confirmed - discounted rate applied", noRepl, "", quietNoReply},
		{"Your reservation is confirmed - see our promotions", noRepl, "", quietNoReply},
		{"Your trip is confirmed. Members save 15% on car hire", noRepl, "", quietNoReply},
		{"Your trip is confirmed - see today's deals", noRepl, "", quietNoReply},
		{"Hotel deals confirmed for summer", plain, promos, quietBulk},
		{"Flash sale: hotel bookings confirmed in seconds", plain, promos, quietBulk},
		{"Ticket sales confirmed for Example Fest", plain, promos, quietBulk},
		{"Book your train tickets early and save", plain, promos, quietBulk},
		{"Your flight tickets, now from £29", plain, promos, quietBulk},
		{"Your event tickets are on sale now", plain, promos, quietBulk},
		{"Your table awaits: 2 for 1 offers", plain, promos, quietBulk},
		{"Plan your itinerary: 30% off flights", plain, promos, quietBulk},
		{"Upcoming trips: 30% off weekend getaways", plain, promos, quietBulk},
		{"Hotel booking confirmed? Save 20% on tours", plain, promos, quietBulk},
		{"Get 20% off your next booking", plain, promos, quietBulk},
		{"Hotels near you from £40", plain, promos, quietBulk},
	}
	// Known misjudgements: subjects the patterns get wrong, pinned at what they
	// do today. Each family has its sentence in docs/service.md, "What the
	// patterns still get wrong". When a pattern improves, move the row up and
	// expect the right answer.
	known = []corpusRow{
		// A real code with an offer word before a hyphen: the veto reads it as
		// an offer, the price of silencing sale-priced and deals-of-the-week.
		{"Your sale-room code is 4829", noRepl, "", quietNoReply},
		// Extra alerts. A code for a thing that a purpose word names.
		{"Your door access code: 4829", noRepl, "", code},
		{"Your early access code", plain, promos, code},
		// A bare code for a thing the veto words don't name.
		{"Your wristband code is 4829", noRepl, "", code},
		{"Your code is 4829 for your parcel", noRepl, "", code},
		{"Your code is 482913 - tracking ref inside", noRepl, "", code},
		{"Use 482913 to sign in to your Example locker", noRepl, "", code},
		{"Your giftcard code is 4829", noRepl, "", code},
		// A notice about codes that names a purpose phrase or OTP.
		{"Never share your OTP with anyone", plain, "", code},
		{"Changes to how we send verification codes", plain, updates, code},
		{"Use this code to verify your wristband", noRepl, "", code},
		// A promotion or news item with a booking noun next to a state word.
		{"Your booking is confirmed - ask about our spa", plain, promos, book},
		{"Flight change: fees waived this summer", plain, promos, book},
		{"Support ticket confirmed: we're on it", noRepl, "", book},
		{"Your hotel's number: 0123 456", plain, "", book},
		// A ticket sale that names the kind of ticket.
		{"Get your train tickets before they sell out", plain, promos, book},
		{"New: boarding passes in the app", plain, promos, book},
		{"Travel itinerary tips for summer", plain, promos, book},
		{"Tips for your upcoming trip", plain, promos, book},
		{"Check-in is now open for summer camp", plain, promos, book},
		{"Itinerary for a perfect weekend", plain, promos, book},

		// Missed alerts. A code with neither a purpose word nor its digits,
		// including a purpose word the list lacks.
		{"Your Example code", noRepl, "", quietNoReply},
		{"Your Example sign-on code", noRepl, "", quietNoReply},
		{"Your code is 55-21-90", noRepl, "", quietNoReply},
		{"Your code - 482913", noRepl, "", quietNoReply},
		// A code not called a code, passcode, PIN, password or link.
		{"Example verification: 482913", noRepl, "", quietNoReply},
		{"Confirm your sign-in request: 482913", noRepl, "", quietNoReply},
		// A code whose purpose follows it with a word that is not a sign-in word.
		{"Your code to access Example", noRepl, "", quietNoReply},
		{"Your Example code to reset your password", noRepl, "", quietNoReply},
		// A PIN or password with no purpose word.
		{"Your Example PIN is 4829", noRepl, "", quietNoReply},
		{"Your Example password is 48291357", noRepl, "", quietNoReply},
		// A bare code from a brand named after a veto or offer word, or with
		// more than two words before "code".
		{"Your Example Rewards code is 482913", noRepl, "", quietNoReply},
		{"Your Example Deals code is 482913", noRepl, "", quietNoReply},
		{"Example Rewards: your code is 482913", noRepl, "", quietNoReply},
		{"Example Post: your code is 482913", noRepl, "", quietNoReply},
		{"Your Example UK Ltd code is 482913", noRepl, "", quietNoReply},
		{"Your new Example account code is 482913", noRepl, "", quietNoReply},
		// A sign-in prompt with no code.
		{"Sign in to Example", noRepl, "", quietNoReply},
		// A booking from a brand, place or event named after an offer word, or
		// quoting an offer.
		{"Your Example Deals booking is confirmed", noRepl, "", quietNoReply},
		{"Your hotel in Sale is confirmed", noRepl, "", quietNoReply},
		{"Booking confirmed: Example Sales Conference", noRepl, "", quietNoReply},
		{"Booking confirmed - save 10% next time", noRepl, "", quietNoReply},
		{"Your booking is confirmed - sale ends Friday", noRepl, "", quietNoReply},
		// A booking with no booking noun next to a state word.
		{"You're going to Leeds!", noRepl, "", quietNoReply},
		{"Your tickets for Example Fest", noRepl, "", quietNoReply},
		{"Your Example Airlines confirmation code is ABC123", noRepl, "", quietNoReply},
		{"Your Example Rail journey is delayed", noRepl, "", quietNoReply},
		// A state word not on the list, or noun and state word too far apart.
		{"Your stay's been extended", noRepl, "", quietNoReply},
		{"Your flight to Paris: gate change", noRepl, "", quietNoReply},
		{"Confirmed booking: Example Inn", noRepl, "", quietNoReply},
		{"Train EX12 to Leeds delayed", noRepl, "", quietNoReply},
		{"Your Example Rail tickets", noRepl, "", quietNoReply},
		// "to save" at the end, or before "on", is read as an offer.
		{"Your boarding pass is ready to save", noRepl, "", quietNoReply},
		{"Your boarding pass is ready to save on your phone", noRepl, "", quietNoReply},
		// A booking named by a fixed phrase in another form.
		{"E-ticket for EX12", noRepl, "", quietNoReply},
		{"Online check-in: EX12", noRepl, "", quietNoReply},
		{"Your table for 4 on Saturday has been cancelled", noRepl, "", quietNoReply},
		{"Your table at Example Kitchen tonight - reminder", noRepl, "", quietNoReply},
	}
	return rows, known
}

// TestSubjectCorpus is the specification of DR rule 3's exceptions: one row per
// subject, each with its sender and Gmail category, run through the whole
// rules. Its sections follow docs/service.md, "Notification rules". Add a row
// for every subject a review or a real misjudgement turns up, then change the
// patterns and the docs until every row passes. Every sender is a stranger on
// example.com, so only rule 3 and what follows it can decide.
func TestSubjectCorpus(t *testing.T) {
	rows, known := subjectCorpus()
	if len(rows) < 150 {
		t.Fatalf("the corpus has %d rows, want at least 150", len(rows))
	}
	if len(known) < 20 {
		t.Fatalf("the corpus has %d known misjudgements, want at least 20", len(known))
	}
	for _, r := range append(rows, known...) {
		h := newHarness(t) // message ids grow with each message, so one harness a row
		var labels []string
		if r.label != "" {
			labels = []string{r.label}
		}
		if got := h.decide(h.message(r.from, r.subject, "", labels...)); got != r.want {
			t.Errorf("%q (%s %s): got %+v, want %+v", r.subject, r.from, r.label, got, r.want)
		}
	}
}

// TestDocsExamples ties the subjects quoted in docs/service.md, "Notification
// rules", to the code. Each case is one quoted subject with the answer the
// docs' sentence gives it. The test fails when the docs no longer quote the
// subject, when subjectCorpus holds no row for it with that answer, when the
// rules answer it differently, when the docs word the answer the other way
// (alert or stay silent), and when the docs quote a subject that has no case.
func TestDocsExamples(t *testing.T) {
	docs, err := os.ReadFile("../../../docs/service.md")
	if err != nil {
		t.Fatal(err)
	}
	corpusRows, knownRows := subjectCorpus()
	corpus := append(corpusRows, knownRows...)
	cases := []struct {
		sentence string
		subject  string
		want     Reason // "" for neither
	}{
		// Sign-in codes: purpose phrases.
		{"purpose word", "Your verification code", ReasonSignInCode},
		{"purpose word", "Your magic link for Example", ReasonSignInCode},
		{"purpose word, never vetoed", "Your Example Deals verification code", ReasonSignInCode},
		// Sign-in codes: other forms.
		{"digits or purpose after", "Your code is 482913", ReasonSignInCode},
		{"digits or purpose after", "482913 is your code", ReasonSignInCode},
		{"digits or purpose after", "Use this code to verify your Example account", ReasonSignInCode},
		{"digits or purpose after", "Use 482913 to sign in to Example", ReasonSignInCode},
		// Sign-in codes: vetoes.
		{"veto word", "Your order code 12345678", ""},
		{"veto word", "Your pickup code is 4829", ""},
		{"veto word", "Your Zip code 94107 delivery update", ""},
		{"veto word", "Your gift card PIN is 1234", ""},
		{"possessive or plural veto word", "Your parcel's code is 4829", ""},
		{"possessive or plural veto word", "Your orders: code 482913", ""},
		{"veto word between digits and code", "482913 is your Example order code", ""},
		// Bookings.
		{"booking", "Booking confirmed: London to Leeds", ReasonBooking},
		{"booking", "Your reservation at Example Bistro is confirmed", ReasonBooking},
		{"booking", "Confirmed: your table for two", ReasonBooking},
		{"booking", "Booking number: AB1234", ReasonBooking},
		{"booking", "Your boarding pass for EX123", ReasonBooking},
		{"booking, comma after the noun", "Your flight, EX123, is delayed", ReasonBooking},
		{"booking, comma after the noun", "Your hotel, Example Inn, is confirmed", ReasonBooking},
		{"booking, spelling", "Checkin now open", ReasonBooking},
		{"booking, spelling", "Your eticket is ready", ReasonBooking},
		{"no booking", "Confirmed booking: Example Inn", ""},
		{"no booking", "Your table for 4 on Saturday has been cancelled", ""},
		{"no booking", "Your support ticket has been updated", ""},
		{"no booking", "Your booking could be cheaper", ""},
		// The offer veto.
		{"offer", "Your reservation is confirmed - £20 off your next stay", ""},
		{"offer", "Your booking is confirmed: save 10% on your next stay", ""},
		{"offer", "Your flight tickets, now from £29", ""},
		{"offer", "Your trip is confirmed - see today's deals", ""},
		{"offer", "Use code 4829 for 10% off", ""},
		{"offer, thousands separator", "Your booking is confirmed - $1,000.00 off your next stay", ""},
		{"offer, closing ellipsis", "Your booking is confirmed - add a car to save…", ""},
		{"hyphen joins words", "Your pre-sale booking is confirmed", ReasonBooking},
		{"hyphen after an offer word", "Your booking is confirmed - sale-priced upgrades inside", ""},
		{"hyphen after an offer word", "Your trip is confirmed - deals-of-the-week inside", ""},
		{"hyphen before an offer word", "Your booking is confirmed - claim your e-voucher", ""},
		{"hyphen before an offer word", "Your flight is confirmed - mega-discount on hotels", ""},
		{"not every save", "Your booking is confirmed - save time and check in online", ReasonBooking},
		{"not every save", "Your reservation is confirmed. Save the date!", ReasonBooking},
		// Known misjudgements, pinned at today's answer.
		{"known: alert that should stay silent", "Your door access code: 4829", ReasonSignInCode},
		{"known: alert that should stay silent", "Never share your OTP with anyone", ReasonSignInCode},
		{"known: alert that should stay silent", "Your wristband code is 4829", ReasonSignInCode},
		{"known: alert that should stay silent", "Get your train tickets before they sell out", ReasonBooking},
		{"known: silent that should alert", "Your Example sign-on code", ""},
		{"known: silent that should alert", "Your code is 55-21-90", ""},
		{"known: silent that should alert", "Example verification: 482913", ""},
		{"known: silent that should alert", "Your Example PIN is 4829", ""},
		{"known: silent that should alert", "Your sale-room code is 4829", ""},
		{"known: silent that should alert", "Your Example Rewards code is 482913", ""},
		{"known: silent that should alert", "Your hotel in Sale is confirmed", ""},
		{"known: silent that should alert", "Booking confirmed - save 10% next time", ""},
		{"known: silent that should alert", "Your Example Rail journey is delayed", ""},
		{"known: silent that should alert", "Your stay's been extended", ""},
		{"known: silent that should alert", "Your table for 4 on Saturday has been cancelled", ""},
		{"known: silent that should alert", "Confirmed booking: Example Inn", ""},
		{"known: to save", "Your boarding pass is ready to save", ""},
		{"known: to save", "Your boarding pass is ready to save on your phone", ""},
	}
	for _, c := range cases {
		quoted := "`" + c.subject + "`"
		at := strings.Index(string(docs), quoted)
		if at < 0 {
			t.Errorf("%s: docs/service.md no longer quotes %s", c.sentence, quoted)
		} else if family, ok := strings.CutPrefix(c.sentence, "known: "); ok {
			// A known row must sit in its own family's bullet in the docs.
			marker := map[string]string{
				"alert that should stay silent": "*Alerts that should stay silent:*",
				"silent that should alert":      "*Real mail that stays silent:*",
				"to save":                       "*Token shapes:*",
			}[family]
			start := strings.Index(string(docs), marker)
			// Each bullet is one line.
			if start < 0 || !strings.Contains(strings.SplitN(string(docs)[start:], "\n", 2)[0], quoted) {
				t.Errorf("%s: docs/service.md does not quote %s under %s", c.sentence, quoted, marker)
			}
		} else {
			wantWord := "silent"
			if c.want != "" {
				wantWord = "alert"
			}
			if said := docsVerdict(string(docs), at, at+len(quoted)); said != wantWord {
				t.Errorf("%s: docs/service.md says %s %s, the case expects %q", c.sentence, quoted, said, wantWord)
			}
		}
		inCorpus := false
		for _, r := range corpus {
			if r.subject == c.subject {
				inCorpus = true
			}
		}
		if !inCorpus {
			t.Errorf("%s: subjectCorpus has no row for %q", c.sentence, c.subject)
		}
		if got, _ := exception(c.subject); got != c.want {
			t.Errorf("%s: %q: got %q, want %q", c.sentence, c.subject, got, c.want)
		}
	}
	// The other way: every quoted subject in the bullets has a case.
	text := string(docs)
	from := strings.Index(text, "**Sign-in codes.**")
	to := strings.Index(text, "**No-reply senders:**")
	if from < 0 || to < from {
		t.Fatal("docs/service.md: cannot find the sign-in, booking and offer bullets")
	}
	have := map[string]bool{}
	for _, c := range cases {
		have[c.subject] = true
	}
	for _, m := range regexp.MustCompile("`([^`]+)`").FindAllStringSubmatch(text[from:to], -1) {
		q := m[1]
		if strings.Contains(q, " ") && strings.ContainsAny(q[:1], "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789[") && !have[q] {
			t.Errorf("docs/service.md quotes %q, which has no case in TestDocsExamples", q)
		}
	}
}

// docsVerdict returns "alert" or "silent": the word the docs give for the
// quote at text[start:end]. It is the first of the two in the rest of the
// quote's sentence (full stops inside backticks do not end it), else the
// nearest one before the quote.
func docsVerdict(text string, start, end int) string {
	verdict := regexp.MustCompile(`alert|silent`)
	stop, in := len(text), false
	for i := end; i < len(text); i++ {
		if text[i] == '`' {
			in = !in
		}
		if !in && (text[i] == '\n' || (text[i] == '.' && (i+1 == len(text) || text[i+1] == ' '))) {
			stop = i
			break
		}
	}
	if m := verdict.FindString(text[end:stop]); m != "" {
		return m
	}
	if all := verdict.FindAllString(text[:start], -1); len(all) > 0 {
		return all[len(all)-1]
	}
	return ""
}

// bulkRow is one row of the bulk corpus: a message with the account's
// history with its sender, its labels and headers, and the decision it gets.
type bulkRow struct {
	name          string
	from, subject string
	thread        string // "w1" is a thread the account wrote in
	wroteTo       bool   // the account has sent mail to the sender
	labels        []string
	headers       []gmail.Header
	want          Decision
}

func hdr(name, value string) gmail.Header { return gmail.Header{Name: name, Value: value} }

// bulkCorpus is the specification of the bulk signals (rules 9 to 13) and of
// how each exception combines with them (rules 4 to 8), both ways: bulk mail
// that stays silent although a rule before would pass its sender, and mail
// that carries a bulk signal and still alerts. "Label_9" stands for the
// digest label's id.
func bulkCorpus() []bulkRow {
	var (
		listID   = hdr("List-Id", "Example Weekly <weekly.news.example.com>")
		unsub    = hdr("List-Unsubscribe", "<mailto:unsubscribe@news.example.com>")
		precBulk = hdr("Precedence", "bulk")
		autoGen  = hdr("Auto-Submitted", "auto-generated")
		shop     = "Example Shop <hello@shop.example.com>"
		lee      = "Lee <lee@example.com>"
	)
	return []bulkRow{
		// Silent: a sender the account wrote to (rule 6) sending bulk mail.
		{"a newsletter from a sender the account once wrote to", shop, "This week at Example Shop", "", true, nil,
			[]gmail.Header{listID, unsub}, Decision{Silent, ReasonListHeader}},
		{"a digest outside the bulk categories", "Example Club <digest@club.example.com>", "Your weekly digest", "", true, nil,
			[]gmail.Header{listID}, Decision{Silent, ReasonListHeader}},
		{"List-Unsubscribe alone", shop, "December news", "", true, nil,
			[]gmail.Header{unsub}, Decision{Silent, ReasonListHeader}},
		{"a header name in another case", shop, "December news", "", true, nil,
			[]gmail.Header{hdr("LIST-ID", "<weekly.news.example.com>")}, Decision{Silent, ReasonListHeader}},
		{"Precedence bulk", shop, "December news", "", true, nil,
			[]gmail.Header{precBulk}, Decision{Silent, ReasonBulkPrecedence}},
		{"Precedence list", shop, "December news", "", true, nil,
			[]gmail.Header{hdr("Precedence", "list")}, Decision{Silent, ReasonBulkPrecedence}},
		{"Precedence junk, in capitals with spaces", shop, "December news", "", true, nil,
			[]gmail.Header{hdr("Precedence", " JUNK ")}, Decision{Silent, ReasonBulkPrecedence}},
		{"Auto-Submitted auto-generated", shop, "Your monthly statement", "", true, nil,
			[]gmail.Header{autoGen}, Decision{Silent, ReasonAutoSubmitted}},
		{"Auto-Submitted with a parameter, in another case", shop, "Your monthly statement", "", true, nil,
			[]gmail.Header{hdr("Auto-Submitted", "Auto-Notified; owner-email=\"hello@shop.example.com\"")}, Decision{Silent, ReasonAutoSubmitted}},
		{"a bulk category from a sender the account never wrote to", lee, "[club] New topic: winter walks", "", false, []string{"CATEGORY_FORUMS"},
			nil, Decision{Silent, ReasonBulkCategory}},
		{"a no-reply sender the account once replied to", "Example Billing <no-reply@billing.example.com>", "Your invoice", "", true, nil,
			nil, Decision{Silent, ReasonNoReply}},
		// Silent: a stranger's list mail outside the bulk categories now names
		// its signal rather than no_rule.
		{"a stranger's list mail outside the bulk categories", "Example News <news@news.example.com>", "Morning briefing", "", false, nil,
			[]gmail.Header{listID, unsub}, Decision{Silent, ReasonListHeader}},
		// Silent: the digest label, when the labeller has already run, still
		// comes before every sender rule.
		{"the digest label on mail from a sender the account wrote to", shop, "December news", "", true, []string{"Label_9"},
			nil, Decision{Silent, ReasonDigest}},

		// Alerts: a reply in a thread the account wrote in, list mail too.
		{"a mailing list reply in a thread the account wrote in", lee, "Re: Plans", "w1", false, []string{"CATEGORY_FORUMS"},
			[]gmail.Header{listID, unsub, hdr("Precedence", "list")}, Decision{TimeSensitive, ReasonThreadReply}},
		{"a list reply in a thread the account wrote in, Auto-Submitted no", lee, "Re: Plans", "w1", false, nil,
			[]gmail.Header{listID, hdr("Auto-Submitted", "no")}, Decision{TimeSensitive, ReasonThreadReply}},
		{"a reply from a no-reply sender in a thread the account wrote in", "Example Support <noreply@support.example.com>", "Re: Plans", "w1", false, nil,
			nil, Decision{TimeSensitive, ReasonThreadReply}},
		// Alerts: a reply in a thread the account wrote in, whatever
		// Auto-Submitted says, as before decision 0045.
		{"a ticket system's reply in a thread the account wrote in", "Sam Agent <help@desk.example.com>", "Re: [HELP-12] Printer still offline", "w1", false, nil,
			[]gmail.Header{autoGen}, Decision{TimeSensitive, ReasonThreadReply}},
		{"an out-of-office reply in a thread the account wrote in", "orga@example.com", "Out of office: Re: Plans", "w1", false, nil,
			[]gmail.Header{hdr("Auto-Submitted", "auto-replied")}, Decision{TimeSensitive, ReasonThreadReply}},
		// Alerts: a VIP, whatever the message carries.
		{"a VIP's newsletter", "A Vip <" + vip + ">", "My monthly letter", "", false, []string{"CATEGORY_PROMOTIONS"},
			[]gmail.Header{listID, unsub, precBulk}, Decision{TimeSensitive, ReasonVIP}},
		{"a VIP's automated mail", vip, "Your shared document", "", false, nil,
			[]gmail.Header{autoGen}, Decision{TimeSensitive, ReasonVIP}},
		// Alerts: sign-in codes and bookings, bulk or not.
		{"a sign-in code carrying every header signal", "Example Accounts <" + noreply + ">", "Your verification code", "", false, []string{"CATEGORY_UPDATES"},
			[]gmail.Header{listID, unsub, precBulk, autoGen}, Decision{Normal, ReasonSignInCode}},
		{"a booking with Precedence bulk", "reservations@hotel.example.com", "Your reservation is confirmed", "", false, nil,
			[]gmail.Header{precBulk, unsub}, Decision{Normal, ReasonBooking}},
		{"an automated booking change", "reservations@hotel.example.com", "Your reservation has been rescheduled", "", false, nil,
			[]gmail.Header{autoGen}, Decision{Normal, ReasonBooking}},
		// Alerts: person-to-person mail from a sender the account wrote to,
		// with header values that are no bulk signal.
		{"mail from a sender the account wrote to", lee, "Lunch on Friday?", "", true, nil,
			nil, Decision{Normal, ReasonWroteTo}},
		{"a bulk category alone, as before decision 0045", lee, "Invitation: Lunch on Friday", "", true, []string{"CATEGORY_UPDATES"},
			nil, Decision{Normal, ReasonWroteTo}},
		{"Auto-Submitted no", lee, "Lunch on Friday?", "", true, nil,
			[]gmail.Header{hdr("Auto-Submitted", " No ")}, Decision{Normal, ReasonWroteTo}},
		{"Precedence first-class", lee, "Lunch on Friday?", "", true, nil,
			[]gmail.Header{hdr("Precedence", "first-class")}, Decision{Normal, ReasonWroteTo}},
		{"empty list headers", lee, "Lunch on Friday?", "", true, nil,
			[]gmail.Header{hdr("List-Id", " "), hdr("List-Unsubscribe", "")}, Decision{Normal, ReasonWroteTo}},
	}
}

// signals lists every bulk signal a message carries, not only the first.
func signals(m gmail.Message) []Reason {
	var out []Reason
	sender := senderAddress(m.Header("From"))
	for _, s := range []struct {
		r  Reason
		ok bool
	}{
		{ReasonBulkCategory, slices.ContainsFunc(bulkCategories, m.HasLabel)},
		{ReasonListHeader, strings.TrimSpace(m.Header("List-Id")) != "" || strings.TrimSpace(m.Header("List-Unsubscribe")) != ""},
		{ReasonBulkPrecedence, bulkPrecedence(m.Header("Precedence"))},
		{ReasonAutoSubmitted, automated(m)},
		{ReasonNoReply, isNoReply(sender)},
	} {
		if s.ok {
			out = append(out, s.r)
		}
	}
	return out
}

// TestBulkCorpus runs every bulk corpus row through the whole rules, and
// checks the corpus covers each signal both ways: a silent row the signal
// decides, and a row that carries the signal and still alerts.
func TestBulkCorpus(t *testing.T) {
	silent, alerting := map[Reason]bool{}, map[Reason]bool{}
	for _, r := range bulkCorpus() {
		t.Run(r.name, func(t *testing.T) {
			h := newHarness(t)
			if r.wroteTo {
				h.gmail.Deliver(gmailtest.Message{ID: "sentrow", ThreadID: "sentrow", LabelIDs: []string{"SENT"},
					Headers: []gmail.Header{{Name: "From", Value: me}, {Name: "To", Value: r.from}}})
			}
			labels := slices.Clone(r.labels)
			for i, l := range labels {
				if l == "Label_9" {
					labels[i] = h.digestID()
				}
			}
			m := h.messageWith(r.from, r.subject, r.thread, r.headers, labels...)
			if got := h.decide(m); got != r.want {
				t.Errorf("got %+v, want %+v", got, r.want)
			}
			if r.want.Level == Silent {
				silent[r.want.Reason] = true
			} else {
				for _, s := range signals(m) {
					alerting[s] = true
				}
			}
		})
	}
	for _, s := range []Reason{ReasonBulkCategory, ReasonListHeader, ReasonBulkPrecedence, ReasonAutoSubmitted, ReasonNoReply, ReasonDigest} {
		if !silent[s] {
			t.Errorf("no silent row is decided by %s", s)
		}
		if s != ReasonDigest && !alerting[s] {
			t.Errorf("no alerting row carries %s", s)
		}
	}
}

// rowOf returns the index in ruleTable of the row whose reasons hold reason.
func rowOf(t *testing.T, reason Reason) int {
	t.Helper()
	for i, rl := range ruleTable {
		if slices.Contains(rl.reasons, reason) {
			return i
		}
	}
	t.Fatalf("no row of ruleTable decides with %s", reason)
	return -1
}

// exception reports which of DR rule 3's exceptions (rules 7 and 8) a subject
// names, if any, by running those two rows' checks in ruleTable's order.
func exception(subject string) (Reason, bool) {
	m := gmail.Message{Headers: []gmail.Header{hdr("Subject", subject)}}
	for _, rl := range ruleTable {
		if rl.reasons[0] != ReasonSignInCode && rl.reasons[0] != ReasonBooking {
			continue
		}
		if reason, ok, _ := rl.check(context.Background(), nil, m, ""); ok {
			return reason, true
		}
	}
	return "", false
}

// orderCase is a message that two adjacent rules of docs/service.md's table
// both match, and the decision the earlier one gives it.
type orderCase struct {
	earlier, later Reason
	want           Decision
	muted          string // a sender to mute first, or ""
	from, subject  string
	thread         string // "w1" is a thread the account wrote in
	labels         []string
}

// orderCases holds one case for each pair of adjacent rules, in the docs'
// order. Every pair can match the same message, so no pair goes untested:
// the bulk signals (rules 9 to 13) are one row of ruleTable, whose own order
// TestBulkSignalOrder checks, so the pairs here run from rule 8 to the bulk
// row and from the bulk row to rule 14.
func orderCases() []orderCase {
	return []orderCase{
		{ReasonMuted, ReasonDigest, Decision{Silent, ReasonMuted},
			unknown, unknown, "Weekly roundup", "", []string{"Label_9"}},
		{ReasonDigest, ReasonOwnMail, Decision{Silent, ReasonDigest},
			"", me, "Weekly roundup", "", []string{"Label_9", "SENT"}},
		{ReasonOwnMail, ReasonVIP, Decision{Silent, ReasonOwnMail},
			"", vip, "Note", "", []string{"SENT"}},
		{ReasonVIP, ReasonThreadReply, Decision{TimeSensitive, ReasonVIP},
			"", vip, "Re: Plans", "w1", nil},
		{ReasonThreadReply, ReasonWroteTo, Decision{TimeSensitive, ReasonThreadReply},
			"", friend, "Re: Plans", "w1", nil},
		{ReasonWroteTo, ReasonSignInCode, Decision{Normal, ReasonWroteTo},
			"", friend, "Your verification code", "", nil},
		{ReasonSignInCode, ReasonBooking, Decision{Normal, ReasonSignInCode},
			"", unknown, "Your booking is confirmed - your verification code", "", nil},
		{ReasonBooking, ReasonBulkCategory, Decision{Normal, ReasonBooking},
			"", unknown, "Booking confirmed: London to Leeds", "", []string{"CATEGORY_PROMOTIONS"}},
		{ReasonNoReply, ReasonNoRule, Decision{Silent, ReasonNoReply},
			"", noreply, "Hello", "", nil},
	}
}

// build makes the case's message in a harness of its own.
func (c orderCase) build(t *testing.T) (*harness, gmail.Message) {
	t.Helper()
	h := newHarness(t)
	if c.muted != "" {
		if err := h.rules.MuteSender(context.Background(), c.muted); err != nil {
			t.Fatal(err)
		}
	}
	labels := slices.Clone(c.labels)
	for i, l := range labels {
		if l == "Label_9" {
			labels[i] = h.digestID()
		}
	}
	return h, h.message(c.from, c.subject, c.thread, labels...)
}

// TestRuleOrder checks the order Decide applies the rules in, through Decide
// itself: for each pair of adjacent rules, a message both match gets the
// earlier rule's decision. The decision each case wants is written in the
// case, not read from ruleTable's labels, so moving rows, or only their
// checks, makes a case fail.
func TestRuleOrder(t *testing.T) {
	cases := orderCases()
	if len(cases) != len(ruleTable)-1 {
		t.Fatalf("%d cases for %d rows of ruleTable, want one per adjacent pair", len(cases), len(ruleTable))
	}
	for i, c := range cases {
		t.Run(string(c.earlier)+" before "+string(c.later), func(t *testing.T) {
			if rowOf(t, c.earlier) != i || rowOf(t, c.later) != i+1 {
				t.Errorf("case %d is for rows %d and %d of ruleTable, want %d and %d", i, rowOf(t, c.earlier), rowOf(t, c.later), i, i+1)
			}
			h, m := c.build(t)
			sender := senderAddress(m.Header("From"))
			for _, reason := range []Reason{c.earlier, c.later} {
				if _, ok, err := ruleTable[rowOf(t, reason)].check(context.Background(), h.rules, m, sender); err != nil || !ok {
					t.Errorf("the row for %s doesn't match the case's message (err %v)", reason, err)
				}
			}
			if got := h.decide(m); got != c.want {
				t.Errorf("Decide = %+v, want %+v", got, c.want)
			}
		})
	}
}

// TestRuleChecksReturnTheirRowsReasons checks that each row's check decides
// only with the reason codes its row lists, so the reasons TestDocsRuleOrder
// reads are the ones the check gives. Every row matches at least one of
// orderCases' messages; TestBulkSignalOrder covers each of the bulk row's
// reasons.
func TestRuleChecksReturnTheirRowsReasons(t *testing.T) {
	matched := make([]bool, len(ruleTable))
	for _, c := range orderCases() {
		h, m := c.build(t)
		sender := senderAddress(m.Header("From"))
		for i, rl := range ruleTable {
			reason, ok, err := rl.check(context.Background(), h.rules, m, sender)
			if err != nil {
				t.Fatalf("row %d on %q: %v", i, c.subject, err)
			}
			if !ok {
				continue
			}
			matched[i] = true
			if !slices.Contains(rl.reasons, reason) {
				t.Errorf("row %d, labelled %v, decided %q with %s", i, rl.reasons, c.subject, reason)
			}
		}
	}
	for i, ok := range matched {
		if !ok {
			t.Errorf("no case's message matches row %d (%v)", i, ruleTable[i].reasons)
		}
	}
}

// The bulk signals decide in the bulk row's order: with every signal on a
// message, the first names the reason; take it away and the next does.
func TestBulkSignalOrder(t *testing.T) {
	m := gmail.Message{LabelIDs: []string{"CATEGORY_UPDATES"}, Headers: []gmail.Header{
		hdr("From", noreply), hdr("List-Id", "<weekly.news.example.com>"), hdr("Precedence", "bulk"), hdr("Auto-Submitted", "auto-generated"),
	}}
	drop := []func(){
		func() { m.LabelIDs = nil },
		func() {
			m.Headers = slices.DeleteFunc(m.Headers, func(h gmail.Header) bool { return h.Name == "List-Id" })
		},
		func() {
			m.Headers = slices.DeleteFunc(m.Headers, func(h gmail.Header) bool { return h.Name == "Precedence" })
		},
		func() {
			m.Headers = slices.DeleteFunc(m.Headers, func(h gmail.Header) bool { return h.Name == "Auto-Submitted" })
		},
		func() { m.Headers = []gmail.Header{hdr("From", unknown)} },
	}
	bulk := ruleTable[rowOf(t, ReasonBulkCategory)]
	if len(bulk.reasons) != len(drop) {
		t.Fatalf("the bulk row has %d reasons, the test drops %d signals", len(bulk.reasons), len(drop))
	}
	for i, want := range bulk.reasons {
		got, ok, _ := bulk.check(context.Background(), nil, m, senderAddress(m.Header("From")))
		if !ok || got != want {
			t.Errorf("step %d: the bulk row's check = %q %v, want %q", i, got, ok, want)
		}
		drop[i]()
	}
	if got, ok, _ := bulk.check(context.Background(), nil, m, unknown); ok {
		t.Errorf("no signal left: the bulk row's check = %q, want none", got)
	}
}

// TestDocsRuleOrder checks that docs/service.md's table lists every reason
// code once, numbered in ruleTable's order, each with its row's level.
// TestRuleOrder checks that ruleTable's order is the order Decide applies.
func TestDocsRuleOrder(t *testing.T) {
	docs, err := os.ReadFile("../../../docs/service.md")
	if err != nil {
		t.Fatal(err)
	}
	text := string(docs)
	from := strings.Index(text, "The rules run in this order")
	to := strings.Index(text, "## Pushes")
	if from < 0 || to < from {
		t.Fatal("docs/service.md: cannot find the rules table")
	}
	// The docs write a level with a hyphen (time-sensitive), the code with an
	// underscore (time_sensitive).
	row := regexp.MustCompile("(?m)^\\| (\\d+) \\|[^|]*\\| ([a-z-]+) \\| `([a-z_]+)` \\|")
	var want, got []string
	for _, rl := range ruleTable {
		for _, reason := range rl.reasons {
			want = append(want, strings.ReplaceAll(rl.level.String(), "_", "-")+" "+string(reason))
		}
	}
	for i, m := range row.FindAllStringSubmatch(text[from:to], -1) {
		if m[1] != fmt.Sprint(i+1) {
			t.Errorf("row %d is numbered %s", i+1, m[1])
		}
		got = append(got, m[2]+" "+m[3])
	}
	if !slices.Equal(got, want) {
		t.Errorf("docs table levels and reasons = %v, want %v", got, want)
	}
}

// TestFeedHeadersAreTheOnesTheRulesRead checks that the change feed asks
// Gmail for exactly the headers rules.go reads, so the metadata read holds
// nothing the rules don't use and misses nothing they do.
func TestFeedHeadersAreTheOnesTheRulesRead(t *testing.T) {
	src, err := os.ReadFile("rules.go")
	if err != nil {
		t.Fatal(err)
	}
	read := map[string]bool{}
	for _, m := range regexp.MustCompile(`\.Header\("([^"]+)"\)`).FindAllStringSubmatch(string(src), -1) {
		read[m[1]] = true
	}
	asked := map[string]bool{}
	for _, h := range feed.Headers {
		asked[h] = true
	}
	if !maps.Equal(read, asked) {
		t.Errorf("rules.go reads %v; the feed asks for %v", slices.Sorted(maps.Keys(read)), feed.Headers)
	}
}

func TestNoReply(t *testing.T) {
	for addr, want := range map[string]bool{
		"noreply@example.com":         true,
		"no-reply@example.com":        true,
		"no_reply@example.com":        true,
		"no.reply@example.com":        true,
		"donotreply@example.com":      true,
		"do-not-reply@example.com":    true,
		"noreply-billing@example.com": true,
		"no-reply+tag@example.com":    true,
		"reply@example.com":           false,
		"nora@example.com":            false,
		"noreplyneeded@example.com":   false,
		"support-noreply@example.com": true,
		"friend@noreply.example.com":  false,
	} {
		if got := isNoReply(addr); got != want {
			t.Errorf("isNoReply(%q) = %v, want %v", addr, got, want)
		}
	}
}

// Under the change feed's limit on attempts, only Gmail refusing a call this
// message asked for counts. A retryable Gmail error reaches the feed as
// retryable, and a store error as transient; neither skips the message.
func TestOnlyErrorsAboutTheMessageCountTowardTheFeedsLimit(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	h.decide(h.message(vip, "Warm the label lookup", "")) // labels.list is now cached
	fd := &feed.Feed{Gmail: h.rules.Gmail, Store: h.store, Handle: h.rules.Handle, Log: h.rules.Log, MaxAttempts: 1}
	if err := fd.Poll(ctx); err != nil { // stores the current history id
		t.Fatal(err)
	}

	// A 503 on the sender's search: retryable, never counted.
	a := h.message(unknown, "Hello", "")
	h.gmail.FailNext(0, 0, http.StatusServiceUnavailable) // history and metadata pass, the search fails
	err := fd.Poll(ctx)
	if !gmail.Retryable(err) {
		t.Fatalf("poll = %v, want a retryable error", err)
	}
	if _, skipped, _ := h.store.Skipped(ctx, a.ID); skipped {
		t.Fatal("a retryable search error skipped the message")
	}
	if calls := h.gmail.Calls(); !strings.HasSuffix(calls[len(calls)-1].Path, "/messages") {
		t.Fatal("the 503 did not land on the search")
	}
	if err := fd.Poll(ctx); err != nil {
		t.Fatalf("poll after the 503 passed: %v", err)
	}
	if done, _ := h.store.Emitted(ctx, a.ID); !done {
		t.Fatal("the message was not handled once the search worked")
	}

	// A 400 on the sender's search is Gmail refusing this message's call: it
	// counts, and at the limit the message is skipped.
	b := h.message("other@example.com", "Hello", "")
	h.gmail.FailNext(0, 0, http.StatusBadRequest)
	if err := fd.Poll(ctx); err != nil {
		t.Fatalf("poll = %v, want the skip to let it go on", err)
	}
	if reason, skipped, _ := h.store.Skipped(ctx, b.ID); !skipped || reason != "handler_error" {
		t.Errorf("a refused search: skipped=%v reason=%q, want handler_error", skipped, reason)
	}

	// A failing store is transient; so is a failing label lookup.
	broken, err := store.Open(ctx, filepath.Join(t.TempDir(), "broken.db"))
	if err != nil {
		t.Fatal(err)
	}
	broken.Close()
	r := &Rules{Gmail: h.rules.Gmail, Store: broken, VIP: h.rules.VIP, Log: h.rules.Log}
	if err := r.Handle(ctx, h.message(vip, "Hi", "")); !feed.IsTransient(err) {
		t.Errorf("store error: %v, want transient", err)
	}
	r = &Rules{Gmail: h.rules.Gmail, Store: h.store, VIP: h.rules.VIP, Log: h.rules.Log}
	m := h.message(vip, "Hi", "")
	h.gmail.FailNext(http.StatusForbidden)
	if err := r.Handle(ctx, m); !feed.IsTransient(err) {
		t.Errorf("label lookup error: %v, want transient", err)
	}
	// A Gmail error that is no answer from Gmail, such as a token error.
	r = &Rules{Gmail: gmail.New(h.gmail.Server.Client(), h.gmail.BaseURL(), badTokens{}), Store: h.store, VIP: h.rules.VIP, Log: h.rules.Log}
	if err := r.Handle(ctx, h.message(vip, "Hi", "")); !feed.IsTransient(err) {
		t.Errorf("token error: %v, want transient", err)
	}
}

type badTokens struct{}

func (badTokens) AccessToken(context.Context) (string, error) {
	return "", errors.New("token refresh failed")
}

// tokensFor is a token source that gives the fake's token for its first ok
// calls and fails after, as a token that stops refreshing would.
type tokensFor struct {
	mu sync.Mutex
	ok int
}

func (s *tokensFor) AccessToken(context.Context) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ok == 0 {
		return "", errors.New("token refresh failed")
	}
	s.ok--
	return gmailtest.AccessToken, nil
}

// pollTransient runs one feed poll with a limit of one attempt over a message
// delivered by deliver, and checks the error is transient and the message
// not skipped. The feed's own Gmail client always works; r's may not.
func (h *harness) pollTransient(r *Rules, deliver func() gmail.Message) {
	h.t.Helper()
	ctx := context.Background()
	fd := &feed.Feed{Gmail: h.gmail.GmailClient(), Store: h.store, Handle: r.Handle, Log: r.Log, MaxAttempts: 1}
	if err := fd.Poll(ctx); err != nil { // stores the current history id
		h.t.Fatal(err)
	}
	m := deliver()
	if err := fd.Poll(ctx); !feed.IsTransient(err) {
		h.t.Errorf("poll = %v, want a transient error", err)
	}
	if _, skipped, _ := h.store.Skipped(ctx, m.ID); skipped {
		h.t.Error("a failure not about the message skipped it")
	}
}

// The paths past the label lookup: a token error on the sender's search and
// on the thread fetch, a 401 or permission 403 on either, and a store error
// reading or writing the sent_to cache. None is about the message.
func TestDependencyErrorsPastTheLabelLookupNeverSkip(t *testing.T) {
	ctx := context.Background()
	// warmed returns Rules over a client whose token works only for the
	// label lookup a first decision makes.
	warmed := func(h *harness) *Rules {
		r := &Rules{Gmail: gmail.New(h.gmail.Server.Client(), h.gmail.BaseURL(), &tokensFor{ok: 1}), Store: h.store, VIP: h.rules.VIP, Log: h.rules.Log}
		if d, err := r.Decide(ctx, h.message(vip, "Warm the label lookup", "")); err != nil || d.Reason != ReasonVIP {
			t.Fatalf("warm-up: %+v, %v", d, err)
		}
		return r
	}
	t.Run("token error on the search", func(t *testing.T) {
		h := newHarness(t)
		h.t = t
		h.pollTransient(warmed(h), func() gmail.Message { return h.message(unknown, "Hello", "") })
	})
	t.Run("token error on the thread", func(t *testing.T) {
		h := newHarness(t)
		h.t = t
		h.pollTransient(warmed(h), func() gmail.Message { return h.message("other@example.com", "Re: Hello", "q1") })
	})
	for _, status := range []int{http.StatusUnauthorized, http.StatusForbidden} {
		t.Run(fmt.Sprintf("%d on the search", status), func(t *testing.T) {
			h := newHarness(t)
			h.t = t
			h.decide(h.message(vip, "Warm the label lookup", ""))
			h.pollTransient(h.rules, func() gmail.Message {
				m := h.message(unknown, "Hello", "")
				h.gmail.FailNext(0, 0, status) // history and metadata pass
				return m
			})
		})
		t.Run(fmt.Sprintf("%d on the thread", status), func(t *testing.T) {
			h := newHarness(t)
			h.t = t
			h.decide(h.message(vip, "Warm the label lookup", ""))
			h.pollTransient(h.rules, func() gmail.Message {
				m := h.message("other@example.com", "Re: Hello", "q1")
				h.gmail.FailNext(0, 0, status)
				return m
			})
		})
	}
	// sqlStmt changes the store's file under it through a second connection.
	sqlStmt := func(h *harness, stmt string) {
		db, err := sql.Open("sqlite", h.db)
		if err != nil {
			t.Fatal(err)
		}
		defer db.Close()
		if _, err := db.ExecContext(ctx, stmt); err != nil {
			t.Fatal(err)
		}
	}
	t.Run("store error reading sent_to", func(t *testing.T) {
		h := newHarness(t)
		h.t = t
		h.decide(h.message(vip, "Warm the label lookup", ""))
		sqlStmt(h, "DROP TABLE sent_to")
		h.pollTransient(h.rules, func() gmail.Message { return h.message(unknown, "Hello", "") })
	})
	t.Run("store error writing sent_to", func(t *testing.T) {
		h := newHarness(t)
		h.t = t
		h.decide(h.message(vip, "Warm the label lookup", ""))
		// A view reads as empty and refuses writes.
		sqlStmt(h, "DROP TABLE sent_to; CREATE VIEW sent_to AS SELECT '' AS address, 0 AS wrote, 0 AS checked_at WHERE 0")
		h.pollTransient(h.rules, func() gmail.Message { return h.message(unknown, "Hello", "") })
	})
}

// A thread deleted between the feed's metadata read and threads.get is no
// reason to stop: the rules go on without it and the poll moves past.
func TestThreadGoneFallsThroughToLaterRules(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t)
	h.decide(h.message(vip, "Warm the label lookup", ""))
	fd := &feed.Feed{Gmail: h.gmail.GmailClient(), Store: h.store, Handle: h.rules.Handle, Log: h.rules.Log, MaxAttempts: 1}
	if err := fd.Poll(ctx); err != nil {
		t.Fatal(err)
	}
	m := h.message("other@example.com", "Your verification code", "q1")
	h.logs.Reset()
	h.gmail.FailNext(0, 0, http.StatusNotFound) // history and metadata pass; threads.get answers 404
	if err := fd.Poll(ctx); err != nil {
		t.Fatalf("poll = %v, want nil", err)
	}
	if done, _ := h.store.Emitted(ctx, m.ID); !done {
		t.Error("the message was not handled")
	}
	if !strings.Contains(h.logs.String(), `"reason":"sign_in_code"`) {
		t.Errorf("want a sign_in_code decision; logs:\n%s", h.logs)
	}
}
