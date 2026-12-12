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
	"net/http"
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
// counts toward the feed's limit on attempts: Gmail refusing, with a 400, the
// thread or search this message's sender or thread asked for. A store error,
// a failed label lookup, a 401 or 403, and any Gmail error that is no answer
// (a network error, a token error) are marked feed.Transient; a retryable Gmail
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
	if reason, ok := exception(m.Header("Subject")); ok {
		return Decision{Normal, reason}, nil
	}
	switch {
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
// address.
func (r *Rules) MuteSender(ctx context.Context, from string) error {
	addr := senderAddress(from)
	if addr == "" {
		return fmt.Errorf("rules: no sender address to mute")
	}
	return r.Store.MuteSender(ctx, addr, r.clock())
}

// senderAddress returns the lower-cased address in a From header, as
// net/mail parses it, or "" if it holds none. Mute, the VIP list and the
// sent_to cache take it as it is, since they never build a query from it;
// only the Gmail search asks for a plain address (wroteTo).
func senderAddress(from string) string {
	a, err := mail.ParseAddress(from)
	if err != nil {
		return ""
	}
	return strings.ToLower(a.Address)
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
// An address that fails plainAddrRe (quotes, spaces, braces, an apostrophe)
// is never put into a search, where it could change the query around it: it
// counts as not written to.
func (r *Rules) wroteTo(ctx context.Context, addr string) (bool, error) {
	if !plainAddrRe.MatchString(addr) {
		return false, nil
	}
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
// Gmail refusing that call itself: a 400. A 401 or 403 is about the
// account's access, and anything else not about the message either, so it
// is marked feed.Transient and never counts toward the feed's limit.
func aboutMessage(err error) error {
	var api *gmail.APIError
	if errors.As(err, &api) && api.Status == http.StatusBadRequest {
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
// service never reads a body. docs/service.md, "Notification rules", states
// each rule below in words, and TestSubjectCorpus is their specification: its
// known-misjudgement rows pin the families "What the patterns still get wrong"
// names. The rules lean toward alerting, since a missed sign-in code costs more
// than an extra alert. A stranger's words are used as data: matched, never
// logged.
//
// A sign-in code is an allow list, not a veto list: a purpose word right
// before code, passcode, PIN, password or link (purposeRe), one of two bare
// forms that carry the code's digits (bareCodeRe), or a code with a sign-in
// verb after it (afterCodeRe). Only the bare and after-code forms have vetoes,
// notSignInWords and offerRe, since only they name no purpose word. A
// booking is a booking noun with a booking-state word, or one of a few fixed
// phrases (bookingRe); offerRe vetoes it. Each pattern is a few short
// alternatives built from the word lists below, so each can be read against
// the docs.
var (
	// codeDigits is a code's digits: 4 to 8 together, or 3 and 3 around a
	// dash or a space.
	codeDigits = `(\d{4,8}|\d{3}[- ]\d{3})`

	// purposeWords say what a code is for.
	purposeWords = `(verification|verify|sign[- ]?in|log[- ]?in|security|one[- ]?time|single[- ]use|otp|2fa|mfa|two[- ]factor|2[- ]factor|two[- ]step|2[- ]step|authentication|auth|authori[sz]ation|access|temporary|magic|activation|recovery|backup|password reset)`
	purposeRe    = regexp.MustCompile(`(?i)\b(` +
		purposeWords + `[- ](codes?|passcodes?|pins?|passwords?|links?)` + // "verification code", "magic link"
		`|otp` + // a one-time password by its initials
		`|(use|enter) ` + codeDigits + ` to (sign[- ]?in|log[- ]?in|verify|confirm)` +
		`)\b`)

	// bareCodeRe is a code with no purpose word: up to two words, then code
	// or passcode, then optionally "is" and a colon, then the digits, at the
	// start of the subject or after "your"; or the digits, "is your", up to
	// three words, then code or passcode. The words before code (group 2 or
	// 8) name the code, and notSignInWords vetoes it by them.
	bareCodeRe = regexp.MustCompile(`(?i)(^|\byour )(([\w'-]+ ){0,2})(code|passcode)( is)?:? ?` + codeDigits + `\b` +
		`|\b` + codeDigits + ` is your (([\w'-]+ ){0,3})(code|passcode)\b`)

	// afterCodeRe is a code whose purpose follows it: code or passcode,
	// optionally "below", then to or for, then a sign-in verb or noun. Like a bare code it names no purpose
	// word, so it has the same vetoes: the words before code ("before") and
	// the words after the verb or noun ("after") are checked against notSignInWords.
	afterCodeRe = regexp.MustCompile(`(?i)\b(?P<before>([\w'-]+ ){0,2})(code|passcode)( below)? (to|for) ` +
		`(sign(ing)?[- ]?in(to)?|log(ging)?[- ]?in(to)?|verify(ing)?|verification|authenticat(e|ing|ion))\b(?P<after>( [\w'-]+){0,3})`)

	// bookingNouns name a booking; bookingStates say what happened to it.
	// "number" counts only with a number after it, optionally after "is", that
	// has a digit in it.
	bookingNouns  = `(booking|reservation|appointment|flight|hotel|stay|table|trip|train|tickets?|e-?tickets?|rental|itinerary)(['’]s)?`
	bookingStates = `(confirmed|confirmation|changed|cancell?ed|canceled|delayed|rescheduled|reminder|reference|change: \w+|number( is)?:? #?\w*\d\w*)`
	bookingRe     = regexp.MustCompile(`(?i)\b(` +
		bookingNouns + `( #?\w*\d\w*)?( (is|are|was|were|has|have|been|now)){0,2}:? ` + bookingStates + // "Booking confirmed", "Flight EX123 is delayed"
		`|your( [^ ]+){0,2} ` + bookingNouns + `( [^ ]+){0,4} ` + bookingStates + // "Your reservation at Example Bistro is confirmed"
		`|(confirmed|confirmation|reminder)(:| of| for)? your ` + bookingNouns + // "Confirmed: your table for two"
		`|your upcoming ` + bookingNouns +
		`|your (train|rail|flight|event) tickets?|e-?tickets?|boarding pass(es)?` +
		`|itinerary (for|is ready|update)|(trip|travel|flight) itinerary` +
		`|check[- ]?in (now )?for your ` + bookingNouns + `|check[- ]?in (is )?(now )?open|online check[- ]?in` +
		`)\b`)
	// offerRe is an offer phrase anywhere in the subject. It vetoes bookings
	// and bare codes, never a purpose phrase. discount, coupon, promo and
	// voucher match as word starts (discounted, promotion); the rest as whole
	// words.
	offerRe = regexp.MustCompile(`(?i)(\d+ ?% off\b|[£$€] ?\d+ off\b|\bsave (up to )?[£$€]?\d|\b(and|to) save\b|\bfrom [£$€] ?\d` +
		`|\b(discount|coupon|promo|voucher)|\b(deals?|offers?|sales?)\b|\bfor less\b|\badd a (car|hotel|room|flight)\b)`)
)

// notSignInWords name codes that are for something other than signing in. A
// bare code (bareCodeRe) named with any of them is no sign-in code. A code
// named with a purpose word is never vetoed.
var notSignInWords = map[string]bool{
	// Shopping and money.
	"order": true, "purchase": true, "product": true, "gift": true, "card": true, "promo": true,
	"promotion": true, "promotional": true, "discount": true, "coupon": true, "voucher": true,
	"referral": true, "reward": true, "rewards": true, "redemption": true, "offer": true, "sale": true,
	// Post and handover.
	"tracking": true, "parcel": true, "package": true, "delivery": true, "pickup": true, "pick-up": true,
	"collection": true, "locker": true, "return": true, "returns": true, "zip": true, "post": true, "postal": true,
	// Places and things.
	"door": true, "gate": true, "entry": true, "building": true, "wifi": true, "wi-fi": true, "qr": true,
	// Bookings and events, which bookingRe judges instead.
	"booking": true, "reservation": true, "flight": true, "hotel": true, "trip": true, "ticket": true,
	"event": true, "reference": true,
	// Other codes.
	"invite": true, "invitation": true, "error": true,
}

// isSignInCode reports whether a subject names a sign-in code: a purpose
// phrase, or, in a subject with no offer phrase, a bare or after-code form none
// of whose naming words is in notSignInWords.
func isSignInCode(subject string) bool {
	if purposeRe.MatchString(subject) {
		return true
	}
	if offerRe.MatchString(subject) {
		return false
	}
	for _, m := range bareCodeRe.FindAllStringSubmatch(subject, -1) {
		if !namesOther(m[2] + " " + m[8]) {
			return true
		}
	}
	before, after := afterCodeRe.SubexpIndex("before"), afterCodeRe.SubexpIndex("after")
	for _, m := range afterCodeRe.FindAllStringSubmatch(subject, -1) {
		if !namesOther(m[before] + " " + m[after]) {
			return true
		}
	}
	return false
}

// namesOther reports whether any of the words naming a bare code is in
// notSignInWords.
func namesOther(words string) bool {
	for _, w := range strings.Fields(strings.ToLower(words)) {
		if notSignInWords[w] {
			return true
		}
	}
	return false
}

// exception reports which of DR rule 3's exceptions a subject names, if any.
func exception(subject string) (Reason, bool) {
	switch {
	case isSignInCode(subject):
		return ReasonSignInCode, true
	case bookingRe.MatchString(subject) && !offerRe.MatchString(subject):
		return ReasonBooking, true
	}
	return "", false
}
