package store

import (
	"context"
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
// held. A token held by another id moves to this one, so one phone is never
// pushed to twice.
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
		 ON CONFLICT (id) DO UPDATE SET token = excluded.token, env = excluded.env, updated_at = excluded.updated_at`,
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

// Devices returns every registered device, by id.
func (s *Store) Devices(ctx context.Context) ([]Device, error) {
	rows, err := s.db.QueryContext(ctx, "SELECT id, token, env FROM devices ORDER BY id")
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

// Delivery states.
const (
	Claimed     = "claimed"     // about to be sent
	Sent        = "sent"        // APNs took it
	Unconfirmed = "unconfirmed" // claimed, but a restart found it never marked sent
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

// MarkSent records that APNs took a claimed push.
func (s *Store) MarkSent(ctx context.Context, messageID, deviceID, kind string) error {
	_, err := s.db.ExecContext(ctx,
		"UPDATE push_deliveries SET state = ? WHERE message_id = ? AND device_id = ? AND kind = ?", Sent, messageID, deviceID, kind)
	return err
}

// ReleaseDelivery undoes a claim whose push did not reach APNs, so a retry
// sends it.
func (s *Store) ReleaseDelivery(ctx context.Context, messageID, deviceID, kind string) error {
	_, err := s.db.ExecContext(ctx,
		"DELETE FROM push_deliveries WHERE message_id = ? AND device_id = ? AND kind = ? AND state = ?", messageID, deviceID, kind, Claimed)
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

// PrunePushes forgets deliveries and alerts recorded before t.
func (s *Store) PrunePushes(ctx context.Context, before time.Time) error {
	if _, err := s.db.ExecContext(ctx, "DELETE FROM push_deliveries WHERE claimed_at < ?", before.Unix()); err != nil {
		return err
	}
	_, err := s.db.ExecContext(ctx, "DELETE FROM notified WHERE notified_at < ?", before.Unix())
	return err
}
