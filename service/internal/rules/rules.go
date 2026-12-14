// Package rules decides whether a new inbox message notifies, and how: not
// at all, at normal level, or as time-sensitive (FOUNDING.md, FR-1 to FR-4,
// FR-8, D6 and D7). docs/service.md, "Notification rules", lists the rules in
// the order they run; the first that matches decides.
//
// It reads only what the change feed already read (labels and the headers in
// feed.Headers: From, Subject and the bulk mail headers) plus, through the
// Gmail client, a thread's label ids and whether a search of sent mail finds
// anything. It never fetches a body. Whether a message is bulk mail is read
// from the message itself (bulkSignal), so no rule waits for the homelab
// digest labeller (decision 0045). A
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
	"unicode"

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
	ReasonMuted          Reason = "muted"           // FR-8: the sender is muted
	ReasonDigest         Reason = "digest"          // D6: the message carries the digest label
	ReasonOwnMail        Reason = "own_mail"        // the account sent it
	ReasonVIP            Reason = "vip"             // DR rule 1: the sender is on the VIP list
	ReasonThreadReply    Reason = "thread_reply"    // DR rule 1: the account wrote in its thread
	ReasonWroteTo        Reason = "wrote_to"        // DR rule 2: the account has sent mail to the sender
	ReasonSignInCode     Reason = "sign_in_code"    // DR rule 3's exception: the subject names a sign-in code
	ReasonBooking        Reason = "booking"         // DR rule 3's exception: the subject names a booking
	ReasonBulkCategory   Reason = "bulk_category"   // DR rule 3: Promotions, Social, Forums or Updates
	ReasonListHeader     Reason = "list_header"     // bulk: a List-Id or List-Unsubscribe header
	ReasonBulkPrecedence Reason = "bulk_precedence" // bulk: Precedence bulk, list or junk
	ReasonAutoSubmitted  Reason = "auto_submitted"  // bulk: Auto-Submitted other than no
	ReasonNoReply        Reason = "no_reply"        // DR rule 3: a no-reply sender
	ReasonNoRule         Reason = "no_rule"         // FR-1: no rule passed it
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
	// DigestLabel is the name of the label whose mail stays silent (D6),
	// an extra signal when the labeller has already run; DefaultDigestLabel
	// if empty.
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

// rule is one row of docs/service.md's "Notification rules" table, or, for
// the bulk row, rows 9 to 13. level is the row's Level column. reasons are
// the reason codes the row can decide with, in the order the table lists
// them. check reports whether the row matches, and with which reason code;
// TestRuleChecksReturnTheirRowsReasons checks it returns only the row's own.
type rule struct {
	level   Level
	reasons []Reason
	check   func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error)
}

// ruleTable is the one place the order of the rules is written down. Decide
// walks it top to bottom and the first row that matches decides; the numbers
// in the comments are the rows of docs/service.md's table. TestDocsRuleOrder
// checks the docs' order, levels and reason codes against this table, and
// TestRuleOrder checks, through Decide, that each row wins over the next on a
// message both match; the bulk signals (rules 9 to 13) are one row, and
// TestBulkSignalOrder checks their order.
var ruleTable = []rule{
	// 1. Mute comes first: nothing overrides it (FR-8).
	{Silent, []Reason{ReasonMuted}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		if sender == "" {
			return "", false, nil
		}
		muted, err := r.Store.Muted(ctx, sender)
		if err != nil {
			return "", false, feed.Transient(err)
		}
		return ReasonMuted, muted, nil
	}},
	// 2. D6: mail the digest labeller has already labelled stays silent. It
	// is an extra signal only: the labeller runs on a timer, so new mail
	// rarely has the label yet, and rules 6 and 9 to 13 catch digest mail
	// without it. No rule waits for it.
	{Silent, []Reason{ReasonDigest}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		digest, err := r.digestLabel(ctx)
		if err != nil {
			return "", false, err
		}
		return ReasonDigest, digest != "" && m.HasLabel(digest), nil
	}},
	// 3. Mail the account sent itself, such as a note to self, never alerts.
	{Silent, []Reason{ReasonOwnMail}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		return ReasonOwnMail, m.HasLabel("SENT"), nil
	}},
	// 4. DR rule 1 (FR-2): a VIP, whatever bulk signal the message carries:
	// the owner named the sender.
	{TimeSensitive, []Reason{ReasonVIP}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		return ReasonVIP, sender != "" && r.VIP.Has(sender), nil
	}},
	// 5. DR rule 1 (FR-2): a new message in a thread the account wrote in,
	// whatever bulk signal it carries, Auto-Submitted too.
	{TimeSensitive, []Reason{ReasonThreadReply}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		wroteInThread, err := r.wroteInThread(ctx, m)
		if err != nil {
			return "", false, err
		}
		return ReasonThreadReply, wroteInThread, nil
	}},
	// 6. DR rule 2 (FR-3): a sender the account has written to, unless the
	// message itself carries a bulk signal (rules 10 to 13), such as that
	// sender's newsletter; a bulk category alone doesn't count. Gmail's
	// IMPORTANT label counts for nothing here or anywhere (D7).
	{Normal, []Reason{ReasonWroteTo}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		if _, ownSignal := messageSignal(m, sender); sender == "" || ownSignal {
			return "", false, nil
		}
		wrote, err := r.wroteTo(ctx, sender)
		if err != nil {
			return "", false, err
		}
		return ReasonWroteTo, wrote, nil
	}},
	// 7. DR rule 3's exception (FR-4): a sign-in code notifies, bulk mail too.
	{Normal, []Reason{ReasonSignInCode}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		return ReasonSignInCode, isSignInCode(m.Header("Subject")), nil
	}},
	// 8. DR rule 3's exception (FR-4): a booking notifies, bulk mail too.
	{Normal, []Reason{ReasonBooking}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		return ReasonBooking, isBooking(m.Header("Subject")), nil
	}},
	// 9 to 13. DR rule 3 (FR-4): bulk mail stays silent, with its first
	// signal as the reason.
	{Silent, []Reason{ReasonBulkCategory, ReasonListHeader, ReasonBulkPrecedence, ReasonAutoSubmitted, ReasonNoReply},
		func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
			bulk, isBulk := bulkSignal(m, sender)
			return bulk, isBulk, nil
		}},
	// 14. FR-1: anything no rule passed stays silent.
	{Silent, []Reason{ReasonNoRule}, func(ctx context.Context, r *Rules, m gmail.Message, sender string) (Reason, bool, error) {
		return ReasonNoRule, true, nil
	}},
}

// Decide applies the rules to one message, in ruleTable's order; the first
// that matches decides, at its row's level. The numbers in ruleTable's
// comments are the rows of docs/service.md's table, "Notification rules",
// which TestDocsRuleOrder checks against ruleTable.
func (r *Rules) Decide(ctx context.Context, m gmail.Message) (Decision, error) {
	sender := senderAddress(m.Header("From"))
	for _, rl := range ruleTable {
		reason, ok, err := rl.check(ctx, r, m, sender)
		if err != nil {
			return Decision{}, err
		}
		if ok {
			return Decision{rl.level, reason}, nil
		}
	}
	return Decision{}, fmt.Errorf("rules: no rule decided")
}

// bulkSignal reports whether a message is bulk mail, by the message alone,
// and its first signal in the order of rules 9 to 13: a bulk category, a
// List-Id or List-Unsubscribe header, Precedence bulk, list or junk,
// Auto-Submitted other than no, and a no-reply sender.
func bulkSignal(m gmail.Message, sender string) (Reason, bool) {
	if slices.ContainsFunc(bulkCategories, m.HasLabel) {
		return ReasonBulkCategory, true
	}
	return messageSignal(m, sender)
}

// messageSignal is bulkSignal without the categories: the first signal of
// rules 10 to 13, which the message's headers or sender carry.
func messageSignal(m gmail.Message, sender string) (Reason, bool) {
	switch {
	case strings.TrimSpace(m.Header("List-Id")) != "" || strings.TrimSpace(m.Header("List-Unsubscribe")) != "":
		return ReasonListHeader, true
	case bulkPrecedence(m.Header("Precedence")):
		return ReasonBulkPrecedence, true
	case automated(m):
		return ReasonAutoSubmitted, true
	case isNoReply(sender):
		return ReasonNoReply, true
	}
	return "", false
}

// bulkPrecedence reports whether a Precedence header's value is bulk, list or
// junk, ignoring case and spaces around it.
func bulkPrecedence(v string) bool {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "bulk", "list", "junk":
		return true
	}
	return false
}

// automated reports whether the message's Auto-Submitted header (RFC 3834)
// says a machine sent it: any value but no, such as auto-generated or
// auto-replied, ignoring case and any parameters after a semicolon.
func automated(m gmail.Message) bool {
	v, _, _ := strings.Cut(m.Header("Auto-Submitted"), ";")
	v = strings.ToLower(strings.TrimSpace(v))
	return v != "" && v != "no"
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
// before code, passcode, PIN, password or link, or OTP (purposeRe), which is
// never vetoed; or one of four code forms that name no purpose word (codeForms),
// each vetoed by notSignInWords and offerRe. A booking is a booking noun with a
// booking-state word, or one of a few fixed phrases (bookingRe); offerRe vetoes
// it. A word, here and in the docs, is a run of characters between spaces, so
// patterns match words as [^ ]+. Each pattern is a few short alternatives built
// from the word lists below, so each can be read against the docs.
var (
	// codeDigits is a code's digits: 4 to 8 together, or 3 and 3 around a
	// dash or a space.
	codeDigits = `(\d{4,8}|\d{3}[- ]\d{3})`

	// purposeWords say what a code is for.
	purposeWords = `(verification|verify|sign[- ]?in|log[- ]?in|security|one[- ]?time|single[- ]use|otp|2fa|mfa|two[- ]factor|2[- ]factor|two[- ]step|2[- ]step|authentication|auth|authori[sz]ation|access|temporary|magic|activation|recovery|backup|password reset)`
	purposeRe    = regexp.MustCompile(`(?i)\b(` +
		purposeWords + `[- ](codes?|passcodes?|pins?|passwords?|links?)` + // "verification code", "magic link"
		`|otp` + // a one-time password by its initials
		`)\b`)

	// signInWords say a code is for signing in, after the code or its digits.
	signInWords = `(sign(ing)?[- ]?in(to)?|log(ging)?[- ]?in(to)?|verify(ing)?|verification|authenticat(e|ing|ion)|confirm(ing)?)`

	// codeForms are the codes that name no purpose word. In each, the group
	// "code" marks where the code is named: every word before it is checked
	// against notSignInWords. The group "after", where there is one, holds
	// the three words after the sign-in word, which are checked too.
	codeForms = []*regexp.Regexp{
		// Up to two words, then code or passcode, optionally "is" and a
		// colon, then the digits, at the start or after "your".
		regexp.MustCompile(`(?i)(^|\byour )([^ ]+ ){0,2}(?P<code>code|passcode)( is)?:? ?` + codeDigits + `\b`),
		// The digits, "is your", up to three words, then code or passcode.
		regexp.MustCompile(`(?i)\b` + codeDigits + ` is your ([^ ]+ ){0,3}(?P<code>code|passcode)\b`),
		// Code or passcode, optionally "below", to or for, then a sign-in word.
		regexp.MustCompile(`(?i)\b(?P<code>code|passcode)( below)? (to|for) ` + signInWords + `\b(?P<after>[^ ]*( [^ ]+){0,3})`),
		// Use or enter, the digits, to, then a sign-in word.
		regexp.MustCompile(`(?i)\b(use|enter) (?P<code>` + codeDigits + `) to ` + signInWords + `\b(?P<after>[^ ]*( [^ ]+){0,3})`),
	}

	// bookingNouns name a booking, in the singular or plural; bookingStates
	// say what happened to it. "number" counts only with a word after it,
	// optionally after "is", that has a digit in it.
	bookingNouns  = `(bookings?|reservations?|appointments?|flights?|hotels?|stays?|tables?|trips?|trains?|e-?tickets?|tickets?|rentals?|itinerary|itineraries)(['’]s)?`
	bookingStates = `(confirmed|confirmation|changed|cancell?ed|canceled|delayed|rescheduled|reminder|reference|change: [^ ]+|number( is)?:? [^ ]*\d[^ ]*)`
	bookingRe     = regexp.MustCompile(`(?i)\b(` +
		bookingNouns + `( [^ ]*\d[^ ]*)?( (is|are|was|were|has|have|been|now)){0,2}:? ` + bookingStates + // "Booking confirmed", "Flight EX123 is delayed"
		`|your( [^ ]+){0,2} ` + bookingNouns + `[,.]?( [^ ]+){0,4} ` + bookingStates + // "Your reservation at Example Bistro is confirmed", "Your flight, EX123, is delayed"
		`|(confirmed|confirmation|reminder|changed|cancell?ed|canceled|delayed|rescheduled)(:| -| of| for)? your( [^ ]+){0,2} ` + bookingNouns + // "Confirmed: your table for two"
		`|your upcoming ` + bookingNouns +
		`|your (train|rail|flight|event) tickets?|your( [^ ]+){0,2} e-?tickets?|boarding pass(es)?` +
		`|itinerary (for|is ready|update)|(trip|travel|flight) itinerary` +
		`|check[- ]?in (now )?for your ` + bookingNouns + `|check[- ]?in (is )?(now )?open` +
		`)\b`)
	// offerEdge and offerEnd are the edges of an offer word. Before it, not a
	// letter, digit or hyphen, so a hyphen joins it to the word before
	// ("pre-sale", "non-discounted"). After it, not a letter or digit: a
	// hyphen ends it, so "sale-priced" and "deals-of-the-week" are offers
	// and "sale-room" is a known misjudgement.
	offerEdge = `(?:^|[^\w-])`
	offerEnd  = `\b`

	// offerRe is an offer phrase anywhere in the subject. It vetoes bookings
	// and the code forms, never a purpose phrase. discount, coupon, promo and
	// voucher match as word starts (discounted, promotion); the rest as whole
	// words; a hyphen before the word joins it to another, so it is no offer
	// (an offer word before a hyphen still is one). An amount may have thousands separators ($1,000.00 off). "and save" and "to save" count only before an amount, "up to",
	// "on", "big" or "more", or at the end of the subject.
	offerRe = regexp.MustCompile(`(?i)(\d+ ?% off\b|[£$€] ?\d+([.,]\d+)* off\b|\bsave (up to )?[£$€]?\d` +
		`|\b(and|to) save( (up to|on|big|more|[£$€]?\d)\b|[\p{P}\s]*$)|\bfrom [£$€] ?\d` +
		`|` + offerEdge + `(discount|coupon|promo|voucher)|` + offerEdge + `(deals?|offers?|sales?)` + offerEnd +
		`|\bfor less\b|\badd a (car|hotel|room|flight)\b)`)

	// offerCompoundRe is an offer word after a hyphen ("e-voucher",
	// "flash-sale", "last-minute-deals", "10%-discount"). Its first group is
	// the word before the hyphen, empty after a symbol; hasOffer ignores the prefixes that only change
	// the offer word's meaning (pre-sale, non-discounted, re-sale).
	offerCompoundRe = regexp.MustCompile(`(?i)(\w*)-(?:(?:discount|coupon|promo|voucher)|(?:deals?|offers?|sales?)` + offerEnd + `)`)
)

// hasOffer reports whether a subject has an offer phrase: offerRe, or an offer
// word after a hyphen, unless the word before the hyphen is pre, non or re.
func hasOffer(subject string) bool {
	if offerRe.MatchString(subject) {
		return true
	}
	for _, m := range offerCompoundRe.FindAllStringSubmatch(subject, -1) {
		switch strings.ToLower(m[1]) {
		case "pre", "non", "re":
		default:
			return true
		}
	}
	return false
}

// notSignInWords name codes that are for something other than signing in. A
// code form with any of them before the code, or in the three words after its
// sign-in word, is no sign-in code. A purpose phrase is never vetoed.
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
// phrase, or, in a subject with no offer phrase, a code form with no word of
// notSignInWords before its code or after its sign-in word.
func isSignInCode(subject string) bool {
	if purposeRe.MatchString(subject) {
		return true
	}
	if hasOffer(subject) {
		return false
	}
	for _, re := range codeForms {
		code, after := re.SubexpIndex("code"), re.SubexpIndex("after")
		for _, m := range re.FindAllStringSubmatchIndex(subject, -1) {
			words := subject[:m[2*code]]
			if after > 0 && m[2*after] >= 0 {
				words += " " + subject[m[2*after]:m[2*after+1]]
			}
			if !namesOther(words) {
				return true
			}
		}
	}
	return false
}

// namesOther reports whether any of the words is in notSignInWords, once
// punctuation is stripped from its ends ("Parcel:" is "parcel").
func namesOther(words string) bool {
	for _, w := range strings.Fields(strings.ToLower(words)) {
		w = strings.TrimFunc(w, func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) })
		// A possessive ("parcel's") or a plural ("orders") names the same thing.
		w = strings.TrimSuffix(strings.TrimSuffix(w, "'s"), "’s")
		if notSignInWords[w] || notSignInWords[strings.TrimSuffix(w, "s")] {
			return true
		}
	}
	return false
}

// isBooking reports whether a subject names a booking: bookingRe, in a
// subject with no offer phrase.
func isBooking(subject string) bool {
	return bookingRe.MatchString(subject) && !hasOffer(subject)
}
