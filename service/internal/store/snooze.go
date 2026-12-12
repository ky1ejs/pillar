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
// The endpoints only record what the app asked (PutSnooze, CancelSnooze);
// the scheduler alone talks to Gmail, one row at a time, so the work on one
// thread never interleaves.
//
//	SnoozePending   stored; the service has not yet made sure Gmail has the
//	                thread out of the inbox and labelled Snoozed (FR-11)
//	SnoozeSnoozed   Gmail has the thread snoozed; waiting for the return time
//	SnoozeReturned  Gmail accepted the return (FR-12); the alert is still to go
//	SnoozeDone      returned and alerted, or the alert given up. Kept for a week
//	                so a repeat of the same thread and time is still one snooze
//	SnoozeCancelled cancelled (FR-15); the service still owes Gmail putting the
//	                thread back in the inbox if it carries Snoozed
//
// Only the first two are listed to the app.
const (
	SnoozePending  = "pending"
	SnoozeSnoozed  = "snoozed"
	SnoozeReturned = "returned"
	SnoozeDone     = "done"
	// SnoozeCancelled is a cancel owed to Gmail.
	SnoozeCancelled = "cancelled"
)

// Snooze is one thread's snooze.
type Snooze struct {
	ThreadID string
	ReturnAt time.Time // to the second
	State    string
	// MessageID is the message the return alerts for, chosen just before
	// Gmail is asked to return the thread.
	MessageID string
	// Arrival is whether the change feed had not yet handled that message
	// when it was chosen, so the return's alert is its arrival alert.
	Arrival bool
}

// PutSnooze snoozes a thread until at, to the second. A repeat of the same
// thread and time changes nothing, whatever the snooze's state but
// cancelled, so a replayed request is one snooze; a new time, or a snooze
// after a cancel, replaces the old and starts the snooze over. It reports
// whether anything changed.
func (s *Store) PutSnooze(ctx context.Context, threadID string, at, now time.Time) (bool, error) {
	res, err := s.db.ExecContext(ctx,
		`INSERT INTO snoozes (thread_id, return_at, state, updated_at) VALUES (?, ?, ?, ?)
		 ON CONFLICT (thread_id) DO UPDATE SET return_at = excluded.return_at, state = excluded.state,
		   message_id = '', arrival = 0, updated_at = excluded.updated_at
		 WHERE snoozes.return_at <> excluded.return_at OR snoozes.state = ?`,
		threadID, at.Unix(), SnoozePending, now.Unix(), SnoozeCancelled)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// CancelSnooze cancels a thread's snooze, in any state, and records that
// Gmail is owed the thread back in the inbox. A thread with no snooze gets
// the same record, so a thread left labelled Snoozed is put back too.
func (s *Store) CancelSnooze(ctx context.Context, threadID string, now time.Time) error {
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO snoozes (thread_id, return_at, state, updated_at) VALUES (?, ?, ?, ?)
		 ON CONFLICT (thread_id) DO UPDATE SET state = excluded.state, message_id = '', arrival = 0, updated_at = excluded.updated_at`,
		threadID, now.Unix(), SnoozeCancelled, now.Unix())
	return err
}

// Snoozes returns every snooze that isn't done, cancels owed included,
// soonest first.
func (s *Store) Snoozes(ctx context.Context) ([]Snooze, error) {
	rows, err := s.db.QueryContext(ctx,
		"SELECT thread_id, return_at, state, message_id, arrival FROM snoozes WHERE state <> ? ORDER BY return_at, thread_id", SnoozeDone)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Snooze{}
	for rows.Next() {
		var z Snooze
		var at int64
		if err := rows.Scan(&z.ThreadID, &at, &z.State, &z.MessageID, &z.Arrival); err != nil {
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
	err := s.db.QueryRowContext(ctx, "SELECT return_at, state, message_id, arrival FROM snoozes WHERE thread_id = ?", threadID).
		Scan(&at, &z.State, &z.MessageID, &z.Arrival)
	if errors.Is(err, sql.ErrNoRows) {
		return Snooze{}, false, nil
	}
	z.ReturnAt = time.Unix(at, 0).UTC()
	return z, err == nil, err
}

// AdvanceSnooze moves z to state to, with messageID, only if its row still
// holds z's return time and state. It reports whether it moved. A move
// takes the next number in the store's event order (SeqKey), so the push
// claims made since it can be told from those made before, whatever the
// wall clock read.
func (s *Store) AdvanceSnooze(ctx context.Context, z Snooze, to, messageID string, now time.Time) (bool, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	seq, err := nextSeq(ctx, tx)
	if err != nil {
		return false, err
	}
	res, err := tx.ExecContext(ctx,
		"UPDATE snoozes SET state = ?, message_id = ?, updated_at = ?, moved_seq = ? WHERE thread_id = ? AND return_at = ? AND state = ?",
		to, messageID, now.Unix(), seq, z.ThreadID, z.ReturnAt.Unix(), z.State)
	if err != nil {
		return false, err
	}
	if n, err := res.RowsAffected(); err != nil || n == 0 {
		return false, err
	}
	return true, tx.Commit()
}

// ChooseReturn readies z's return, in one transaction, if z's row still
// holds z's return time and state: it records each message in back (the
// messages the return brings to the inbox) as handled by the change feed,
// and saves messageID as the message the return alerts for, with whether its
// arrival is the return's: true if the feed had not handled it before. It
// reports whether the row held, and that arrival.
func (s *Store) ChooseReturn(ctx context.Context, z Snooze, back []string, messageID string, now time.Time) (bool, bool, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, false, err
	}
	defer tx.Rollback()
	arrival := false
	for _, id := range back {
		res, err := tx.ExecContext(ctx,
			"INSERT INTO feed_emitted (message_id, emitted_at) VALUES (?, ?) ON CONFLICT DO NOTHING", id, now.Unix())
		if err != nil {
			return false, false, err
		}
		if n, err := res.RowsAffected(); err != nil {
			return false, false, err
		} else if id == messageID && n == 1 {
			arrival = true
		}
	}
	res, err := tx.ExecContext(ctx,
		"UPDATE snoozes SET message_id = ?, arrival = ?, updated_at = ? WHERE thread_id = ? AND return_at = ? AND state = ?",
		messageID, arrival, now.Unix(), z.ThreadID, z.ReturnAt.Unix(), z.State)
	if err != nil {
		return false, false, err
	}
	if n, err := res.RowsAffected(); err != nil || n == 0 {
		return false, false, err
	}
	return true, arrival, tx.Commit()
}

// DropSnooze removes z only if its row still holds z's return time and
// state.
func (s *Store) DropSnooze(ctx context.Context, z Snooze) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM snoozes WHERE thread_id = ? AND return_at = ? AND state = ?",
		z.ThreadID, z.ReturnAt.Unix(), z.State)
	return err
}

// PruneSnoozes forgets snoozes done before t.
func (s *Store) PruneSnoozes(ctx context.Context, before time.Time) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM snoozes WHERE state = ? AND updated_at < ?", SnoozeDone, before.Unix())
	return err
}
