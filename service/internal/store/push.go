package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"time"
)

// Device is a registered APNs device token.
type Device struct {
	ID    string // the app's own id for its install
	Token string // the APNs device token, lower-case hex
	Env   string // sandbox or production
}

// PutDevice stores a device's token and environment, replacing what that id
// held, and enables it again if it was disabled. A token held by another id
// moves to this one, so one phone is never pushed to twice.
func (s *Store) PutDevice(ctx context.Context, d Device, t time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, "DELETE FROM devices WHERE token = ? AND id <> ?", d.Token, d.ID); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO devices (id, token, env, updated_at) VALUES (?, ?, ?, ?)
		 ON CONFLICT (id) DO UPDATE SET token = excluded.token, env = excluded.env, updated_at = excluded.updated_at,
		   unknown_failures = 0, disabled = 0`,
		d.ID, d.Token, d.Env, t.Unix()); err != nil {
		return err
	}
	return tx.Commit()
}

// DeleteDevice removes a device. Removing one that isn't there changes
// nothing.
func (s *Store) DeleteDevice(ctx context.Context, id string) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM devices WHERE id = ?", id)
	return err
}

// DropToken removes a device only while it still holds token, so a token
// APNs refused can't remove the one the app registered since.
func (s *Store) DropToken(ctx context.Context, id, token string) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM devices WHERE id = ? AND token = ?", id, token)
	return err
}

// Devices returns every registered device that isn't disabled, by id.
func (s *Store) Devices(ctx context.Context) ([]Device, error) {
	rows, err := s.db.QueryContext(ctx, "SELECT id, token, env FROM devices WHERE disabled = 0 ORDER BY id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Device
	for rows.Next() {
		var d Device
		if err := rows.Scan(&d.ID, &d.Token, &d.Env); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// Delivery states. A push is claimed before it is sent; then exactly one of
// these happens to the claim:
//
//	event                                                   claim becomes
//	APNs answers 200                                        Sent
//	APNs answers with a known refusal, or the request was   released: the row is deleted,
//	  never written (dial, TLS, signing, allow list)          so a retry may send it
//	APNs answers with a reason the service doesn't know     Failed: not sent again
//	the request was written and no answer came (timeout,    Unconfirmed: not sent again
//	  reset, cancelled mid-send), or a restart finds it
//	  still Claimed
//
// Only Sent counts as delivered.
const (
	Claimed     = "claimed"
	Sent        = "sent"
	Failed      = "failed"
	Unconfirmed = "unconfirmed"
)

// ClaimDelivery records that one kind of push for a message is going to a
// device. It reports true if this call claimed it, and otherwise the state
// of the earlier claim. The claim records t, and the store's event order as
// it stands (SeqKey).
func (s *Store) ClaimDelivery(ctx context.Context, messageID, deviceID, kind string, t time.Time) (bool, string, error) {
	res, err := s.db.ExecContext(ctx,
		`INSERT INTO push_deliveries (message_id, device_id, kind, state, claimed_at, seq)
		 VALUES (?, ?, ?, ?, ?, `+currentSeq+`) ON CONFLICT DO NOTHING`,
		messageID, deviceID, kind, Claimed, t.Unix())
	if err != nil {
		return false, "", err
	}
	if n, err := res.RowsAffected(); err != nil || n == 1 {
		return n == 1, Claimed, err
	}
	var state string
	err = s.db.QueryRowContext(ctx,
		"SELECT state FROM push_deliveries WHERE message_id = ? AND device_id = ? AND kind = ?", messageID, deviceID, kind).Scan(&state)
	return false, state, err
}

// SettleDelivery moves a claimed push to Sent, Failed or Unconfirmed. A push
// that isn't Claimed is left as it is.
func (s *Store) SettleDelivery(ctx context.Context, messageID, deviceID, kind, state string) error {
	_, err := s.db.ExecContext(ctx,
		"UPDATE push_deliveries SET state = ? WHERE message_id = ? AND device_id = ? AND kind = ? AND state = ?",
		state, messageID, deviceID, kind, Claimed)
	return err
}

// ReleaseDelivery deletes a claimed push that certainly never reached APNs,
// so a retry sends it. A settled push is left as it is.
func (s *Store) ReleaseDelivery(ctx context.Context, messageID, deviceID, kind string) error {
	_, err := s.db.ExecContext(ctx,
		"DELETE FROM push_deliveries WHERE message_id = ? AND device_id = ? AND kind = ? AND state = ?", messageID, deviceID, kind, Claimed)
	return err
}

// UnknownFailure counts one more push a device's token was refused for a
// reason the service doesn't know, and returns the run's length.
func (s *Store) UnknownFailure(ctx context.Context, deviceID string) (int, error) {
	var n int
	err := s.db.QueryRowContext(ctx,
		"UPDATE devices SET unknown_failures = unknown_failures + 1 WHERE id = ? RETURNING unknown_failures", deviceID).Scan(&n)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return n, err
}

// DeviceDelivered ends a device's run of unknown failures.
func (s *Store) DeviceDelivered(ctx context.Context, deviceID string) error {
	_, err := s.db.ExecContext(ctx, "UPDATE devices SET unknown_failures = 0 WHERE id = ? AND unknown_failures <> 0", deviceID)
	return err
}

// DisableDevice stops pushes to a device until the app registers it again.
func (s *Store) DisableDevice(ctx context.Context, deviceID string) error {
	_, err := s.db.ExecContext(ctx, "UPDATE devices SET disabled = 1 WHERE id = ?", deviceID)
	return err
}

// UnconfirmClaims marks every claim still unsent as unconfirmed and returns
// the message ids they were for. At start no push is in flight, so such a
// claim was left by a crash or a failed release: APNs may or may not have
// taken it. It is never sent again, and never counts as sent.
func (s *Store) UnconfirmClaims(ctx context.Context) ([]string, error) {
	rows, err := s.db.QueryContext(ctx,
		"UPDATE push_deliveries SET state = ? WHERE state = ? RETURNING message_id", Unconfirmed, Claimed)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// Notified is one message that alerted (FR-9). It holds ids and codes only.
type Notified struct {
	MessageID string
	Level     string
	Reason    string
	At        time.Time
}

// RecordNotified records that a message alerted. A message is recorded once,
// at its first alert.
func (s *Store) RecordNotified(ctx context.Context, n Notified) error {
	if n.MessageID == "" {
		return errors.New("store: notified record with no message id")
	}
	_, err := s.db.ExecContext(ctx,
		"INSERT INTO notified (message_id, level, reason, notified_at) VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING",
		n.MessageID, n.Level, n.Reason, n.At.Unix())
	return err
}

// NotifiedSince returns the messages that alerted at or after t, oldest
// first.
func (s *Store) NotifiedSince(ctx context.Context, t time.Time) ([]Notified, error) {
	rows, err := s.db.QueryContext(ctx,
		"SELECT message_id, level, reason, notified_at FROM notified WHERE notified_at >= ? ORDER BY notified_at, message_id", t.Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Notified{}
	for rows.Next() {
		var n Notified
		var at int64
		if err := rows.Scan(&n.MessageID, &n.Level, &n.Reason, &at); err != nil {
			return nil, err
		}
		n.At = time.Unix(at, 0).UTC()
		out = append(out, n)
	}
	return out, rows.Err()
}

// SeqKey is the kv key of the store's event order: a counter that rises by
// one as the change feed begins each poll (BeginFeedPass) and as a snooze
// moves (AdvanceSnooze). A claim records it as it stands. So a claim made
// after a poll began, or after a snooze moved, records at least that poll's
// or move's number, and one made before records less, whatever the wall
// clock read at each.
const SeqKey = "store.seq"

// currentSeq is an SQL expression for the event order as it stands.
const currentSeq = "COALESCE((SELECT CAST(value AS INTEGER) FROM kv WHERE key = '" + SeqKey + "'), 0)"

// nextSeq raises the event order by one in tx and returns the new number.
func nextSeq(ctx context.Context, tx *sql.Tx) (int64, error) {
	var n int64
	err := tx.QueryRowContext(ctx,
		`INSERT INTO kv (key, value) VALUES (?, '1')
		 ON CONFLICT (key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT)
		 RETURNING CAST(value AS INTEGER)`, SeqKey).Scan(&n)
	return n, err
}

// FeedPassedKey is the kv key of the time, in Unix seconds, the change feed
// last began a poll that it then finished: every message that arrived before
// it has been handled, given up or left behind, and the feed will never offer
// it again. FeedPassedSeqKey holds the same poll's number in the event order
// (SeqKey).
const (
	FeedPassedKey    = "feed.passed_at"
	FeedPassedSeqKey = "feed.passed_seq"
)

// FeedPass is one poll of the change feed, begun but maybe not finished.
type FeedPass struct {
	At  time.Time // when it began, by the wall clock
	seq int64     // its number in the event order
}

// BeginFeedPass records that the change feed begins a poll at t, before it
// reads the poll's history, and returns it for FinishFeedPass.
func (s *Store) BeginFeedPass(ctx context.Context, t time.Time) (FeedPass, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return FeedPass{}, err
	}
	defer tx.Rollback()
	n, err := nextSeq(ctx, tx)
	if err != nil {
		return FeedPass{}, err
	}
	return FeedPass{At: t, seq: n}, tx.Commit()
}

// FinishFeedPass records that the change feed finished poll p, so it has
// passed every message that arrived before p began (FeedPassedKey).
func (s *Store) FinishFeedPass(ctx context.Context, p FeedPass) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for k, v := range map[string]int64{FeedPassedKey: p.At.Unix(), FeedPassedSeqKey: p.seq} {
		if _, err := tx.ExecContext(ctx,
			"INSERT INTO kv (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
			k, strconv.FormatInt(v, 10)); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// SetFeedPassed records a poll that began at t and has finished, in one
// call: BeginFeedPass then FinishFeedPass. In the event order it begins now,
// after every claim made so far.
func (s *Store) SetFeedPassed(ctx context.Context, t time.Time) error {
	p, err := s.BeginFeedPass(ctx, t)
	if err != nil {
		return err
	}
	return s.FinishFeedPass(ctx, p)
}

// PrunePushes forgets alerts recorded before t, and the delivery claims made
// before t that nothing will try again. A claim is kept while either might:
//
//   - the change feed, until it finishes a poll begun after the claim
//     (FinishFeedPass). It retries a passing failure without limit, and the
//     retry, even after a restart, must find the claims of the try before;
//     with no poll finished yet, every claim is kept. "Begun after" holds by
//     the event order (SeqKey) and by the clock: the poll's number is above
//     the claim's, and it began in a later second than the claim. The order
//     is what keeps a claim the feed may retry after the clock was set back;
//     the clock reading only ever keeps a claim longer;
//   - a snooze return still being alerted (state returned), for the claims
//     made since it returned, by the event order.
//
// Every other claim goes once it is older than t, however the message left
// the feed: emitted, skipped, gone, out of the inbox, or behind an expired
// history id.
func (s *Store) PrunePushes(ctx context.Context, before time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var passed [2]int64
	found := true
	for i, k := range []string{FeedPassedKey, FeedPassedSeqKey} {
		var v string
		err := tx.QueryRowContext(ctx, "SELECT value FROM kv WHERE key = ?", k).Scan(&v)
		if errors.Is(err, sql.ErrNoRows) {
			found = false
			break
		}
		if err != nil {
			return err
		}
		if passed[i], err = strconv.ParseInt(v, 10, 64); err != nil {
			return fmt.Errorf("store: %s holds %q: %w", k, v, err)
		}
	}
	if found {
		if _, err := tx.ExecContext(ctx,
			`DELETE FROM push_deliveries WHERE claimed_at < min(?, ?) AND seq < ?
			 AND NOT EXISTS (SELECT 1 FROM snoozes z WHERE z.state = ? AND z.message_id = push_deliveries.message_id
			   AND z.moved_seq <= push_deliveries.seq)`,
			before.Unix(), passed[0], passed[1], SnoozeReturned); err != nil {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM notified WHERE notified_at < ?", before.Unix()); err != nil {
		return err
	}
	return tx.Commit()
}
