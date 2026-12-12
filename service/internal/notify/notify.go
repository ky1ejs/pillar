// Package notify joins the notification rules to APNs: for each new inbox
// message the change feed hands on, it asks the rules, sends an alert to every
// registered device if they pass it, sends every device a silent push so the
// app syncs (FR-33), and records each alert for the weekly list (FR-9).
//
// Delivery is at most once per message, device and kind of push. Each push is
// claimed in the store before it is sent, and the claim then settles by what
// is known of the send (the table is on store.Claimed):
//
//   - APNs answered 200: sent.
//   - APNs answered with a refusal the service knows, or the request was never
//     written (dial, DNS or TLS failure, signing, the allow list): released,
//     so the feed's retry of the message sends it, to that device alone.
//   - APNs answered with a reason the service doesn't know: failed, for that
//     device and this push only. The message carries on, and a device that
//     runs to MaxUnknownFailures of these in a row is disabled.
//   - The request was written and no answer came (a timeout, a reset, a
//     context cancelled mid-send): unconfirmed. APNs may have taken it, so it
//     is never sent again, even though the alert may have been lost.
//   - A claim still open at start (a crash mid-send): unconfirmed, by Recover.
//
// Only a sent push counts: the notified list holds a message once APNs took
// its alert for at least one device.
//
// Logs carry message ids, a short hash of a device token, and APNs's status
// and reason. Never a token, never mail.
package notify

import (
	"context"
	"log/slog"
	"strconv"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
	"github.com/ky1ejs/pillar/service/internal/feed"
	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/rules"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Sender sends one push to one device: *apns.Client.
type Sender interface {
	Send(ctx context.Context, env apns.Env, device string, p apns.Push) error
}

// Kinds of push, as recorded in the store's deliveries.
const (
	kindAlert = "alert"
	kindSync  = "sync"
)

// DefaultMaxUnknownFailures is MaxUnknownFailures's default.
const DefaultMaxUnknownFailures = 5

// retention is how long the notified list is kept, and the least time a
// delivery claim is kept; a claim the feed or a snooze return may still try
// again is kept longer (store.PrunePushes).
const retention = 7 * 24 * time.Hour

// Notifier is the change feed's handler. Rules, Store and Log are required.
type Notifier struct {
	Rules *rules.Rules
	Store *store.Store
	// APNs sends the pushes. Nil means pushes are off: decisions are logged
	// and nothing is sent or recorded.
	APNs Sender
	Log  *slog.Logger
	// MaxUnknownFailures is how many pushes in a row a device may have
	// refused for reasons the service doesn't know before it is disabled;
	// DefaultMaxUnknownFailures if zero.
	MaxUnknownFailures int

	now func() time.Time
}

func (n *Notifier) clock() time.Time {
	if n.now != nil {
		return n.now()
	}
	return time.Now()
}

// Handle decides for one message, logs the decision (message id, level and
// reason code only), then sends its alert, if it has one, and the silent
// push. Errors follow the feed's contract, by apns.Classify: a push APNs
// refused for its payload or headers counts toward the feed's limit; APNs
// unreachable, busy or silent after a send, or refusing the service's key or
// settings, is marked feed.Backoff; a store error is marked feed.Transient; a
// refused device token, or a reason the service doesn't know, is that
// device's failure and no error.
func (n *Notifier) Handle(ctx context.Context, m gmail.Message) error {
	d, err := n.Rules.Decide(ctx, m)
	if err != nil {
		return err
	}
	n.Log.Info("notification decision", "message_id", m.ID, "notify", d.Level.String(), "reason", string(d.Reason))
	if n.APNs == nil {
		return nil
	}
	alertErr := n.Alert(ctx, m.ID, d)
	_, syncErr := n.fanout(ctx, m.ID, kindSync, apns.Sync(n.clock()))
	if err := n.Store.PrunePushes(ctx, n.clock().Add(-retention)); err != nil && syncErr == nil {
		syncErr = feed.Transient(err)
	}
	// An error about the message wins over a passing one, so it counts.
	for _, err := range []error{alertErr, syncErr} {
		if err != nil && !feed.IsTransient(err) {
			return err
		}
	}
	if alertErr != nil {
		return alertErr
	}
	return syncErr
}

// Alert sends the alert for messageID at d's level to every registered device
// that has not had it, and records it in the notified list once any device
// has. A silent decision, or pushes off, sends nothing.
func (n *Notifier) Alert(ctx context.Context, messageID string, d rules.Decision) error {
	return n.alert(ctx, messageID, kindAlert, d)
}

// ReasonSnooze is the reason code of a snooze's return alert.
const ReasonSnooze rules.Reason = "snooze"

// SnoozeAlert sends a returning snooze's alert (FR-12), at the normal level.
// arrival says the change feed had not handled the message before the
// return took it over: then this is the message's one arrival alert, claimed
// under the same key as Handle's (message, device, alert), so whichever of
// the feed and the return claims a device first sends and the other sends
// nothing, at the level of the first. Otherwise the message's arrival was
// the feed's, and this is a reminder claimed by the return time, once per
// return. Either way a retried return never alerts a device twice. Claims
// past the retention that nothing will try again are pruned first, as Handle
// does, so an old arrival alert can't silence the return. Errors are Alert's.
func (n *Notifier) SnoozeAlert(ctx context.Context, messageID string, returnAt time.Time, arrival bool) error {
	if err := n.Store.PrunePushes(ctx, n.clock().Add(-retention)); err != nil {
		return feed.Transient(err)
	}
	kind := kindAlert
	if !arrival {
		kind = "snooze:" + strconv.FormatInt(returnAt.Unix(), 10)
	}
	return n.alert(ctx, messageID, kind, rules.Decision{Level: rules.Normal, Reason: ReasonSnooze})
}

func (n *Notifier) alert(ctx context.Context, messageID, kind string, d rules.Decision) error {
	if d.Level == rules.Silent || n.APNs == nil {
		return nil
	}
	held, err := n.fanout(ctx, messageID, kind, apns.Alert(messageID, d.Level == rules.TimeSensitive, n.clock()))
	if held > 0 {
		rec := store.Notified{MessageID: messageID, Level: d.Level.String(), Reason: string(d.Reason), At: n.clock()}
		if rerr := n.Store.RecordNotified(ctx, rec); rerr != nil && err == nil {
			err = feed.Transient(rerr)
		}
	}
	return err
}

// Recover marks every push a crash left claimed but unsettled as unconfirmed, so
// it is neither sent again nor counted as sent, and logs the message ids. Call
// it once at start, before the feed runs.
func (n *Notifier) Recover(ctx context.Context) error {
	ids, err := n.Store.UnconfirmClaims(ctx)
	if err != nil {
		return err
	}
	if len(ids) > 0 {
		n.Log.Warn("pushes left unconfirmed by a restart; not sent again", "count", len(ids), "message_ids", ids)
	}
	return nil
}

// fanout sends p to every device that has no claim on this message's push of
// this kind, and settles each claim. It returns how many devices APNs took
// the push for, now or before, and the error that matters most: one that
// counts toward the message's attempts (a refused payload), else a passing
// one.
func (n *Notifier) fanout(ctx context.Context, messageID, kind string, p apns.Push) (int, error) {
	devices, err := n.Store.Devices(ctx)
	if err != nil {
		return 0, feed.Transient(err)
	}
	// Settling must outlive a cancelled send, or the claim stays open.
	settleCtx := context.WithoutCancel(ctx)
	held := 0
	var counts, passing error
	storeErr := func(err error) {
		if err != nil {
			passing = feed.Transient(err)
		}
	}
	for _, d := range devices {
		claimed, state, err := n.Store.ClaimDelivery(ctx, messageID, d.ID, kind, n.clock())
		if err != nil {
			passing = feed.Transient(err)
			continue
		}
		if !claimed {
			// Sent counts; failed and unconfirmed are never sent again (they
			// were logged when they settled), nor is a claim still open.
			if state == store.Sent {
				held++
			}
			continue
		}
		err = n.APNs.Send(ctx, apns.Env(d.Env), d.Token, p)
		if err == nil {
			held++
			storeErr(n.Store.SettleDelivery(settleCtx, messageID, d.ID, kind, store.Sent))
			storeErr(n.Store.DeviceDelivered(settleCtx, d.ID))
			continue
		}
		log := n.Log.With("message_id", messageID, "device", apns.TokenHash(d.Token), "kind", kind, "err", err)
		if apns.MaybeDelivered(err) {
			// APNs may have taken it: never send it again, never count it.
			storeErr(n.Store.SettleDelivery(settleCtx, messageID, d.ID, kind, store.Unconfirmed))
			log.Warn("no answer from APNs after sending; the push is unconfirmed and won't be sent again")
			passing = feed.Backoff(err)
			continue
		}
		class := apns.Classify(err)
		if class == apns.Unknown {
			// APNs answered, about this device or this push: not the
			// message's fault, so it carries on. A run of these disables the
			// device.
			storeErr(n.Store.SettleDelivery(settleCtx, messageID, d.ID, kind, store.Failed))
			log.Error("APNs refused a push for a reason the service doesn't know")
			run, ferr := n.Store.UnknownFailure(settleCtx, d.ID)
			storeErr(ferr)
			if ferr == nil && run >= n.maxUnknown() {
				storeErr(n.Store.DisableDevice(settleCtx, d.ID))
				n.Log.Error("disabled a device after a run of refusals for reasons the service doesn't know; registering it again enables it",
					"device", apns.TokenHash(d.Token), "refusals", run)
			}
			continue
		}
		// APNs answered with a refusal it explains, or never saw the
		// request: release the claim so a retry may send it.
		storeErr(n.Store.ReleaseDelivery(settleCtx, messageID, d.ID, kind))
		switch class {
		case apns.Device:
			// The token is dead or not for this app, not the message: drop it
			// and carry on.
			storeErr(n.Store.DropToken(settleCtx, d.ID, d.Token))
			log.Info("dropped a device token APNs refused")
		case apns.Message:
			counts = err
			log.Error("APNs refused this push")
		case apns.Service:
			passing = feed.Backoff(err)
			log.Error("APNs refused the service's key or settings; backing off")
		default:
			passing = feed.Backoff(err)
			log.Warn("push failed before APNs took it; backing off")
		}
	}
	if counts != nil {
		return held, counts
	}
	return held, passing
}

func (n *Notifier) maxUnknown() int {
	if n.MaxUnknownFailures > 0 {
		return n.MaxUnknownFailures
	}
	return DefaultMaxUnknownFailures
}
