package store

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

// Senders are stored by address as the caller gives it. The notification
// rules pass addresses lower-cased, so one sender is one row.

// MuteSender records that mail from address stays silent from t on. Muting
// a muted sender changes nothing.
func (s *Store) MuteSender(ctx context.Context, address string, t time.Time) error {
	_, err := s.db.ExecContext(ctx,
		"INSERT INTO muted_senders (address, muted_at) VALUES (?, ?) ON CONFLICT DO NOTHING", address, t.Unix())
	return err
}

// Muted reports whether address is a muted sender.
func (s *Store) Muted(ctx context.Context, address string) (bool, error) {
	var one int
	err := s.db.QueryRowContext(ctx, "SELECT 1 FROM muted_senders WHERE address = ?", address).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

// SentTo returns the cached answer to whether the account has sent mail to
// address, and when it was checked. ok is false when nothing is cached.
func (s *Store) SentTo(ctx context.Context, address string) (wrote bool, checked time.Time, ok bool, err error) {
	var w, at int64
	err = s.db.QueryRowContext(ctx, "SELECT wrote, checked_at FROM sent_to WHERE address = ?", address).Scan(&w, &at)
	if errors.Is(err, sql.ErrNoRows) {
		return false, time.Time{}, false, nil
	}
	if err != nil {
		return false, time.Time{}, false, err
	}
	return w != 0, time.Unix(at, 0), true, nil
}

// SetSentTo caches whether the account has sent mail to address, checked at t.
func (s *Store) SetSentTo(ctx context.Context, address string, wrote bool, t time.Time) error {
	w := 0
	if wrote {
		w = 1
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO sent_to (address, wrote, checked_at) VALUES (?, ?, ?)
		 ON CONFLICT (address) DO UPDATE SET wrote = excluded.wrote, checked_at = excluded.checked_at`, address, w, t.Unix())
	return err
}
