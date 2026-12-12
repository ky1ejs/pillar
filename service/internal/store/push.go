package store

import (
	"context"
	"database/sql"
	"errors"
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
// of the earlier claim.
func (s *Store) ClaimDelivery(ctx context.Context, messageID, deviceID, kind string, t time.Time) (bool, string, error) {
	res, err := s.db.ExecContext(ctx,
		"INSERT INTO push_deliveries (message_id, device_id, kind, state, claimed_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING",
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

// MarkDropped records that the change feed stopped offering a message it
// never finished (it was deleted, or left the inbox, before a retry), so its
// delivery claims age out like a finished message's. It does so only if the
// message has an alert claim, meaning the feed already alerted for it: the
// record is the same as MarkEmitted's, which tells a snooze return that the
// arrival alert was the feed's. A message the feed never pushed for is left
// alone, so a return that takes it over still sends its arrival alert.
func (s *Store) MarkDropped(ctx context.Context, messageID string, t time.Time) error {
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO feed_emitted (message_id, emitted_at)
		 SELECT ?1, ?2 WHERE EXISTS (SELECT 1 FROM push_deliveries WHERE message_id = ?1 AND kind = 'alert')
		 ON CONFLICT DO NOTHING`, messageID, t.Unix())
	return err
}

// PrunePushes forgets alerts recorded before t, and the delivery claims of
// messages the change feed finished (emitted or skipped) before t. A claim for
// a message the feed has not finished is kept however old it is: the feed
// retries a passing failure without limit, and a retry that finds no claim
// would push again to a device that already took the message. The finish time
// is read from feed_emitted and feed_skipped in the same statement, not
// guessed from the claim's age. PruneEmitted and PruneFailures delete a
// message's claims together with its feed record, so none outlives it.
func (s *Store) PrunePushes(ctx context.Context, before time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx,
		`DELETE FROM push_deliveries WHERE message_id IN
		   (SELECT message_id FROM feed_emitted WHERE emitted_at < ?1
		    UNION SELECT message_id FROM feed_skipped WHERE skipped_at < ?1)`, before.Unix()); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM notified WHERE notified_at < ?", before.Unix()); err != nil {
		return err
	}
	return tx.Commit()
}
