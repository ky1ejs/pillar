// Package notify joins the notification rules to APNs: for each new inbox
// message the change feed hands on, it asks the rules, sends an alert to every
// registered device if they pass it, sends every device a silent push so the
// app syncs (FR-33), and records each alert for the weekly list (FR-9).
//
// Delivery is at most once per message, device and kind of push. Each push is
// claimed in the store before it is sent and marked sent once APNs takes it.
// When APNs did not take it (unreachable, 429, 5xx, a refused payload) the
// claim is released, so the feed's retry of the message sends to those
// devices alone and never again to one that took it. A claim a crash left
// unsent is marked unconfirmed at the next start (Recover): it is never sent
// again and never counts as sent. A push whose answer never came (a timeout)
// is released too, so if APNs did take it, the retry alerts that device a
// second time; the alert's collapse id, its message id, makes the second
// replace the first in Notification Centre, but it can still sound.
//
// Logs carry message ids, a short hash of a device token, and APNs's status
// and reason. Never a token, never mail.
package notify

import (
	"context"
	"log/slog"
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

// retention is how long deliveries and the notified list are kept: the
// weekly list's week.
const retention = 7 * 24 * time.Hour

// Notifier is the change feed's handler. Rules, Store and Log are required.
type Notifier struct {
	Rules *rules.Rules
	Store *store.Store
	// APNs sends the pushes. Nil means pushes are off: decisions are logged
	// and nothing is sent or recorded.
	APNs Sender
	Log  *slog.Logger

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
// refused for its payload or headers, or for a reason the service doesn't
// know, counts toward the feed's limit; APNs unreachable or busy, or refusing
// the service's key or settings, is marked feed.Backoff; a store error is
// marked feed.Transient; a refused device token is dropped and is no error.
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
// has. A silent decision, or pushes off, sends nothing. It is one call for
// any caller with a message id and a decision, such as a snooze returning a
// thread with its newest message.
func (n *Notifier) Alert(ctx context.Context, messageID string, d rules.Decision) error {
	if d.Level == rules.Silent || n.APNs == nil {
		return nil
	}
	held, err := n.fanout(ctx, messageID, kindAlert, apns.Alert(messageID, d.Level == rules.TimeSensitive, n.clock()))
	if held > 0 {
		rec := store.Notified{MessageID: messageID, Level: d.Level.String(), Reason: string(d.Reason), At: n.clock()}
		if rerr := n.Store.RecordNotified(ctx, rec); rerr != nil && err == nil {
			err = feed.Transient(rerr)
		}
	}
	return err
}

// Recover marks every push a crash left claimed but unsent as unconfirmed, so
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
// this kind. It returns how many devices APNs took the push for, now or
// before, and the error that matters most: one that counts toward the
// message's attempts (a refused payload, an unknown reason), else a passing
// one.
func (n *Notifier) fanout(ctx context.Context, messageID, kind string, p apns.Push) (int, error) {
	devices, err := n.Store.Devices(ctx)
	if err != nil {
		return 0, feed.Transient(err)
	}
	held := 0
	var counts, passing error
	for _, d := range devices {
		claimed, state, err := n.Store.ClaimDelivery(ctx, messageID, d.ID, kind, n.clock())
		if err != nil {
			passing = feed.Transient(err)
			continue
		}
		if !claimed {
			if state == store.Sent {
				held++
			} else {
				// Claimed or unconfirmed: APNs may have it. At most once means
				// it is not sent again, and it doesn't count as sent.
				n.Log.Info("push not confirmed; not sent again", "message_id", messageID, "device", apns.TokenHash(d.Token), "kind", kind)
			}
			continue
		}
		err = n.APNs.Send(ctx, apns.Env(d.Env), d.Token, p)
		if err == nil {
			held++
			if merr := n.Store.MarkSent(context.WithoutCancel(ctx), messageID, d.ID, kind); merr != nil {
				passing = feed.Transient(merr)
			}
			continue
		}
		log := n.Log.With("message_id", messageID, "device", apns.TokenHash(d.Token), "kind", kind, "err", err)
		// The push did not land. Release it so a retry sends it, even if ctx
		// was cancelled mid-send.
		if rerr := n.Store.ReleaseDelivery(context.WithoutCancel(ctx), messageID, d.ID, kind); rerr != nil {
			passing = feed.Transient(rerr)
		}
		switch apns.Classify(err) {
		case apns.Device:
			// The token is dead or not for this app, not the message: drop it
			// and carry on.
			if derr := n.Store.DropToken(ctx, d.ID, d.Token); derr != nil {
				passing = feed.Transient(derr)
			}
			log.Info("dropped a device token APNs refused")
		case apns.Message:
			counts = err
			log.Error("APNs refused this push")
		case apns.Unknown:
			// Counted, so the feed's limit bounds it; the device is kept.
			counts = err
			log.Error("APNs refused a push for a reason the service doesn't know")
		case apns.Service:
			passing = feed.Backoff(err)
			log.Error("APNs refused the service's key or settings; backing off")
		default:
			passing = feed.Backoff(err)
			log.Warn("push failed; backing off")
		}
	}
	if counts != nil {
		return held, counts
	}
	return held, passing
}
