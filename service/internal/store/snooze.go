package store

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

// Snooze states. A snooze moves through them in order; every move is
// conditional on the row still holding the return time and state the
// scheduler read, so a snooze changed or cancelled meanwhile is left alone.
//
//	SnoozePending   stored; the service has not yet made sure Gmail has the
//	                thread out of the inbox and labelled Snoozed (FR-11)
//	SnoozeSnoozed   Gmail has the thread snoozed; waiting for the return time
//	SnoozeReturned  Gmail accepted the return (FR-12); the alert is still to go
//	SnoozeDone      returned and alerted, or the alert given up. Kept for a week
//	                so a repeat of the same thread and time is still one snooze
//
// Only the first two are listed to the app.
const (
	SnoozePending  = "pending"
	SnoozeSnoozed  = "snoozed"
	SnoozeReturned = "returned"
	SnoozeDone     = "done"
)

// Snooze is one thread's snooze.
type Snooze struct {
	ThreadID string
	ReturnAt time.Time // to the second
	State    string
	// MessageID is the message the return alerts for, once returned.
	MessageID string
}

// PutSnooze snoozes a thread until at, to the second. A repeat of the same
// thread and time changes nothing, whatever the snooze's state, so a replayed
// request is one snooze; a new time replaces the old and starts the snooze
// over. It reports whether anything changed.
func (s *Store) PutSnooze(ctx context.Context, threadID string, at, now time.Time) (bool, error) {
	res, err := s.db.ExecContext(ctx,
		`INSERT INTO snoozes (thread_id, return_at, state, updated_at) VALUES (?, ?, ?, ?)
		 ON CONFLICT (thread_id) DO UPDATE SET return_at = excluded.return_at, state = excluded.state,
		   message_id = '', updated_at = excluded.updated_at
		 WHERE snoozes.return_at <> excluded.return_at`,
		threadID, at.Unix(), SnoozePending, now.Unix())
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// CancelSnooze removes a thread's snooze unless it is done. Cancelling one
// that isn't there changes nothing.
func (s *Store) CancelSnooze(ctx context.Context, threadID string) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM snoozes WHERE thread_id = ? AND state <> ?", threadID, SnoozeDone)
	return err
}

// Snoozes returns every snooze that isn't done, soonest first.
func (s *Store) Snoozes(ctx context.Context) ([]Snooze, error) {
	rows, err := s.db.QueryContext(ctx,
		"SELECT thread_id, return_at, state, message_id FROM snoozes WHERE state <> ? ORDER BY return_at, thread_id", SnoozeDone)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Snooze{}
	for rows.Next() {
		var z Snooze
		var at int64
		if err := rows.Scan(&z.ThreadID, &at, &z.State, &z.MessageID); err != nil {
			return nil, err
		}
		z.ReturnAt = time.Unix(at, 0).UTC()
		out = append(out, z)
	}
	return out, rows.Err()
}

// GetSnooze returns a thread's snooze in any state, and false if it has none.
func (s *Store) GetSnooze(ctx context.Context, threadID string) (Snooze, bool, error) {
	z := Snooze{ThreadID: threadID}
	var at int64
	err := s.db.QueryRowContext(ctx, "SELECT return_at, state, message_id FROM snoozes WHERE thread_id = ?", threadID).
		Scan(&at, &z.State, &z.MessageID)
	if errors.Is(err, sql.ErrNoRows) {
		return Snooze{}, false, nil
	}
	z.ReturnAt = time.Unix(at, 0).UTC()
	return z, err == nil, err
}

// AdvanceSnooze moves z to state to, with messageID, only if its row still
// holds z's return time and state. It reports whether it moved.
func (s *Store) AdvanceSnooze(ctx context.Context, z Snooze, to, messageID string, now time.Time) (bool, error) {
	res, err := s.db.ExecContext(ctx,
		"UPDATE snoozes SET state = ?, message_id = ?, updated_at = ? WHERE thread_id = ? AND return_at = ? AND state = ?",
		to, messageID, now.Unix(), z.ThreadID, z.ReturnAt.Unix(), z.State)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// DropSnooze removes z only if its row still holds z's return time and isn't
// done.
func (s *Store) DropSnooze(ctx context.Context, z Snooze) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM snoozes WHERE thread_id = ? AND return_at = ? AND state <> ?",
		z.ThreadID, z.ReturnAt.Unix(), SnoozeDone)
	return err
}

// PruneSnoozes forgets snoozes done before t.
func (s *Store) PruneSnoozes(ctx context.Context, before time.Time) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM snoozes WHERE state = ? AND updated_at < ?", SnoozeDone, before.Unix())
	return err
}
