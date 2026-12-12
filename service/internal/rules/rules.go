// Package rules decides whether a new inbox message notifies, and how: not
// at all, at normal level, or as time-sensitive (FOUNDING.md, FR-1 to FR-4,
// FR-8, D6 and D7). docs/service.md, "Notification rules", lists the rules in
// the order they run; the first that matches decides.
//
// It reads only what the change feed already read (labels and the From and
// Subject headers) plus, through the Gmail client, a thread's label ids and
// whether a search of sent mail finds anything. It never fetches a body. A
// decision carries a reason code, and only the code and the message id are
// logged.
package rules

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/mail"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Level is how a message notifies.
type Level int

const (
	Silent        Level = iota // no alert
	Normal                     // an alert at normal level
	TimeSensitive              // an alert that breaks through a Focus allowing time-sensitive alerts
)

func (l Level) String() string {
	switch l {
	case Normal:
		return "normal"
	case TimeSensitive:
		return "time_sensitive"
	}
	return "silent"
}

// Reason is a decision's reason code. Each rule has its own.
type Reason string

const (
	ReasonMuted        Reason = "muted"         // FR-8: the sender is muted
	ReasonDigest       Reason = "digest"        // D6: the message carries the digest label
	ReasonOwnMail      Reason = "own_mail"      // the account sent it
	ReasonVIP          Reason = "vip"           // DR rule 1: the sender is on the VIP list
	ReasonThreadReply  Reason = "thread_reply"  // DR rule 1: the account wrote in its thread
	ReasonWroteTo      Reason = "wrote_to"      // DR rule 2: the account has sent mail to the sender
	ReasonSignInCode   Reason = "sign_in_code"  // DR rule 3's exception: the subject names a sign-in code
	ReasonBooking      Reason = "booking"       // DR rule 3's exception: the subject names a booking
	ReasonBulkCategory Reason = "bulk_category" // DR rule 3: Promotions, Social, Forums or Updates
	ReasonNoReply      Reason = "no_reply"      // DR rule 3: a no-reply sender
	ReasonNoRule       Reason = "no_rule"       // FR-1: no rule passed it
)

// Decision is what the rules decided for one message.
type Decision struct {
	Level  Level
	Reason Reason
}

// DefaultDigestLabel is the digest label's name unless configured otherwise.
const DefaultDigestLabel = "Digest"

// Gmail's category labels that DR rule 3 keeps silent.
var bulkCategories = []string{"CATEGORY_PROMOTIONS", "CATEGORY_SOCIAL", "CATEGORY_FORUMS", "CATEGORY_UPDATES"}

const (
	// How long a cached "has written to" answer stands. Yes rarely turns to
	// no, so it stands far longer than no, which a first reply can change.
	wroteToFor    = 30 * 24 * time.Hour
	notWroteToFor = 24 * time.Hour
	// How long the digest label's id is trusted before labels.list is asked
	// again, so a label made, renamed or deleted takes effect within this.
	labelFor = time.Hour
)

// Rules decides. Gmail, Store, VIP and Log are required.
type Rules struct {
	Gmail *gmail.Client
	Store *store.Store
	VIP   *VIPList
	Log   *slog.Logger
	// DigestLabel is the name of the label whose mail is ignored (D6);
	// DefaultDigestLabel if empty.
	DigestLabel string

	now func() time.Time

	mu        sync.Mutex
	digestID  string // "" when no label has that name
	digestAt  time.Time
	digestSet bool
}

func (r *Rules) clock() time.Time {
	if r.now != nil {
		return r.now()
	}
	return time.Now()
}

// Handle decides for one message and logs the decision with the message id
// and reason code only. It is the change feed's handler. An error leaves the
// message for the feed to offer again. Only an error about this message
// counts toward the feed's limit on attempts: Gmail refusing, with a 4xx, the
// thread or search this message's sender or thread asked for. A store error,
// a failed label lookup, and any Gmail error that is not such an answer (a
// network error, a token error) are marked feed.Transient; a retryable Gmail
// error or a sign-out stays visible as one through the wrapping.
func (r *Rules) Handle(ctx context.Context, m gmail.Message) error {
	d, err := r.Decide(ctx, m)
	if err != nil {
		return err
	}
	r.Log.Info("notification decision", "message_id", m.ID, "notify", d.Level.String(), "reason", string(d.Reason))
	return nil
}

// Decide applies the rules to one message, in order; the first that matches
// decides.
func (r *Rules) Decide(ctx context.Context, m gmail.Message) (Decision, error) {
	sender := senderAddress(m.Header("From"))

	// Mute comes first: nothing overrides it (FR-8).
	if sender != "" {
		muted, err := r.Store.Muted(ctx, sender)
		if err != nil {
			return Decision{}, feed.Transient(err)
		}
		if muted {
			return Decision{Silent, ReasonMuted}, nil
		}
	}
	// D6: the digest labeller's mail is ignored.
	digest, err := r.digestLabel(ctx)
	if err != nil {
		return Decision{}, err
	}
	if digest != "" && m.HasLabel(digest) {
		return Decision{Silent, ReasonDigest}, nil
	}
	// Mail the account sent itself, such as a note to self, never alerts.
	if m.HasLabel("SENT") {
		return Decision{Silent, ReasonOwnMail}, nil
	}

	// DR rule 1 (FR-2): a VIP, or a new message in a thread the account wrote in.
	if sender != "" && r.VIP.Has(sender) {
		return Decision{TimeSensitive, ReasonVIP}, nil
	}
	wroteInThread, err := r.wroteInThread(ctx, m)
	if err != nil {
		return Decision{}, err
	}
	if wroteInThread {
		return Decision{TimeSensitive, ReasonThreadReply}, nil
	}

	// DR rule 2 (FR-3): a sender the account has written to. Gmail's
	// IMPORTANT label counts for nothing here or anywhere (D7).
	if sender != "" {
		wrote, err := r.wroteTo(ctx, sender)
		if err != nil {
			return Decision{}, err
		}
		if wrote {
			return Decision{Normal, ReasonWroteTo}, nil
		}
	}

	// DR rule 3 (FR-4): sign-in codes and bookings notify; bulk categories
	// and no-reply senders stay silent.
	subject := m.Header("Subject")
	switch {
	case signInCodeRe.MatchString(subject):
		return Decision{Normal, ReasonSignInCode}, nil
	case bookingRe.MatchString(subject):
		return Decision{Normal, ReasonBooking}, nil
	case slices.ContainsFunc(bulkCategories, m.HasLabel):
		return Decision{Silent, ReasonBulkCategory}, nil
	case isNoReply(sender):
		return Decision{Silent, ReasonNoReply}, nil
	}

	// FR-1: anything no rule passed stays silent.
	return Decision{Silent, ReasonNoRule}, nil
}

// MuteSender mutes the sender of a From header value, or a bare address, so
// their later mail stays silent (FR-8). It returns an error if from holds no
// plain address.
func (r *Rules) MuteSender(ctx context.Context, from string) error {
	addr := senderAddress(from)
	if addr == "" {
		return fmt.Errorf("rules: no plain sender address to mute")
	}
	return r.Store.MuteSender(ctx, addr, r.clock())
}

// senderAddress returns the lower-cased address in a From header, or "" if
// it has none that looks like a plain address. Only a plain address is muted,
// looked up or put into a search.
func senderAddress(from string) string {
	a, err := mail.ParseAddress(from)
	if err != nil {
		return ""
	}
	addr := strings.ToLower(a.Address)
	if !plainAddrRe.MatchString(addr) {
		return ""
	}
	return addr
}

// digestLabel returns the digest label's id, or "" if the mailbox has no
// label of that name, asking labels.list at most once per labelFor.
func (r *Rules) digestLabel(ctx context.Context) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.clock()
	if r.digestSet && now.Sub(r.digestAt) < labelFor {
		return r.digestID, nil
	}
	name := r.DigestLabel
	if name == "" {
		name = DefaultDigestLabel
	}
	labels, err := r.Gmail.Labels(ctx)
	if err != nil {
		// The label list says nothing about this message.
		return "", feed.Transient(err)
	}
	r.digestID = ""
	for _, l := range labels {
		if l.Type == "user" && strings.EqualFold(l.Name, name) {
			r.digestID = l.ID
			break
		}
	}
	r.digestAt, r.digestSet = now, true
	return r.digestID, nil
}

// wroteInThread reports whether another message of m's thread is one the
// account sent. A message whose id is its thread's id started the thread, so
// nothing the account sent can come before it, and Gmail isn't asked.
func (r *Rules) wroteInThread(ctx context.Context, m gmail.Message) (bool, error) {
	if m.ThreadID == "" || m.ThreadID == m.ID || !gmail.ValidID(m.ThreadID) {
		return false, nil
	}
	msgs, err := r.Gmail.Thread(ctx, m.ThreadID)
	if gmail.IsNotFound(err) {
		return false, nil
	}
	if err != nil {
		return false, aboutMessage(err)
	}
	for _, tm := range msgs {
		if tm.ID != m.ID && slices.Contains(tm.LabelIDs, "SENT") {
			return true, nil
		}
	}
	return false, nil
}

// wroteTo reports whether the account's sent mail has ever gone to addr, as
// homelab's gmail-mcp labeller asks it, caching the answer in the store.
// addr has passed plainAddrRe, so it cannot change the search around it.
func (r *Rules) wroteTo(ctx context.Context, addr string) (bool, error) {
	now := r.clock()
	wrote, checked, ok, err := r.Store.SentTo(ctx, addr)
	if err != nil {
		return false, feed.Transient(err)
	}
	if ok {
		age := now.Sub(checked)
		if (wrote && age < wroteToFor) || (!wrote && age < notWroteToFor) {
			return wrote, nil
		}
	}
	ids, err := r.Gmail.Search(ctx, fmt.Sprintf("in:sent {to:%s cc:%s bcc:%s}", addr, addr, addr), 1)
	if err != nil {
		return false, aboutMessage(err)
	}
	wrote = len(ids) > 0
	if err := r.Store.SetSentTo(ctx, addr, wrote, now); err != nil {
		return false, feed.Transient(err)
	}
	return wrote, nil
}

// aboutMessage passes on a Gmail error from a call this message asked for
// (its thread, its sender's search) as about the message only when it is
// Gmail's answer refusing that call: a 4xx that is not retryable. Anything
// else is marked feed.Transient, so it never counts toward the feed's limit.
func aboutMessage(err error) error {
	var api *gmail.APIError
	if errors.As(err, &api) && api.Status >= 400 && api.Status < 500 && !gmail.Retryable(err) {
		return err
	}
	return feed.Transient(err)
}

// noReplyRe matches the local part of a no-reply address: noreply,
// no-reply, no_reply, donotreply, do-not-reply and the like, as the whole
// local part or one of its -, _, . or + separated parts, such as
// noreply-billing, support.noreply or no-reply+tag.
var noReplyRe = regexp.MustCompile(`(^|[-_.+])(no|do[-_.]?not)[-_.]?reply([-_.+]|$)`)

func isNoReply(addr string) bool {
	local, _, ok := strings.Cut(addr, "@")
	return ok && noReplyRe.MatchString(local)
}

// The exceptions to DR rule 3 are told apart by the subject alone, since the
// service never reads a body. A sign-in code's subject names the code; a
// booking's names a confirmed booking or reservation, a ticket, a boarding
// pass or an itinerary. The patterns ask for a phrase, not a lone word, so
// "Book now" or "Complete your booking and save" stay silent. They are a
// stranger's words used as data: matched, never logged.
var (
	signInCodeRe = regexp.MustCompile(`(?i)\b(` +
		`(verification|security|sign[- ]?in|log[- ]?in|one[- ]time|confirmation|authentication|2fa|two[- ]factor)[- ](code|passcode|pin)` +
		`|one[- ]time password|passcode|otp` +
		`|\d{4,8} is your( [a-z0-9]+)* code` +
		`)\b`)
	bookingRe = regexp.MustCompile(`(?i)\b(` +
		`(booking|reservation) (is )?(confirmed|confirmation|reference|number)` +
		`|confirm(ed|ation)(:| of| for)? your (booking|reservation|stay|flight|table|trip)` +
		`|(flight|hotel|table|trip|stay) (is )?confirmed` +
		`|boarding pass|e-?tickets?|your itinerary` +
		`)\b`)
)
