// Package store is the service's SQLite database: one file at a configured
// path, with versioned migrations. It uses modernc.org/sqlite, a pure-Go
// driver, so the image builds with CGO disabled.
//
// Later features add their tables by appending to migrations. Never edit or
// reorder a migration that has shipped: a database records how many it has
// applied and runs only the ones after that.
package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"path/filepath"
	"time"

	_ "modernc.org/sqlite" // registers the "sqlite" driver
)

// migrations, in order. Entry i takes a database from version i to i+1.
var migrations = []string{
	// 1: key-value settings, such as the Gmail history id, and the messages
	// the change feed has emitted, so none is emitted twice.
	`CREATE TABLE kv (
		key   TEXT PRIMARY KEY,
		value TEXT NOT NULL
	) STRICT;
	CREATE TABLE feed_emitted (
		message_id TEXT PRIMARY KEY,
		emitted_at INTEGER NOT NULL
	) STRICT;`,
	// 2: messages the change feed gave up on. feed_failures counts a message's
	// failed attempts, so the count survives a restart; feed_skipped records
	// each message the feed stopped retrying, with a reason code.
	`CREATE TABLE feed_failures (
		message_id TEXT PRIMARY KEY,
		attempts   INTEGER NOT NULL,
		failed_at  INTEGER NOT NULL
	) STRICT;
	CREATE TABLE feed_skipped (
		message_id TEXT PRIMARY KEY,
		reason     TEXT NOT NULL,
		skipped_at INTEGER NOT NULL
	) STRICT;`,
	// 3: the notification rules' senders. muted_senders holds senders muted
	// with "less like this" (FR-8); sent_to caches whether the account has
	// sent mail to an address (DR rule 2), and when that was checked.
	`CREATE TABLE muted_senders (
		address  TEXT PRIMARY KEY,
		muted_at INTEGER NOT NULL
	) STRICT;
	CREATE TABLE sent_to (
		address    TEXT PRIMARY KEY,
		wrote      INTEGER NOT NULL,
		checked_at INTEGER NOT NULL
	) STRICT;`,
	// 4: pushes. devices holds each registered APNs device token, one row per
	// token, with its run of failures for reasons the service doesn't know
	// and whether that run disabled it; push_deliveries records each push
	// claimed for a device and its state (store/push.go), so a retried
	// message never pushes twice to a device; notified records each message
	// that alerted (FR-9).
	`CREATE TABLE devices (
		id         TEXT PRIMARY KEY,
		token      TEXT NOT NULL UNIQUE,
		env        TEXT NOT NULL,
		updated_at INTEGER NOT NULL,
		unknown_failures INTEGER NOT NULL DEFAULT 0,
		disabled   INTEGER NOT NULL DEFAULT 0
	) STRICT;
	CREATE TABLE push_deliveries (
		message_id TEXT NOT NULL,
		device_id  TEXT NOT NULL,
		kind       TEXT NOT NULL,
		state      TEXT NOT NULL,
		claimed_at INTEGER NOT NULL,
		PRIMARY KEY (message_id, device_id, kind)
	) STRICT;
	CREATE TABLE notified (
		message_id  TEXT PRIMARY KEY,
		level       TEXT NOT NULL,
		reason      TEXT NOT NULL,
		notified_at INTEGER NOT NULL
	) STRICT;
	CREATE INDEX notified_by_time ON notified (notified_at);`,
	// 5: snoozes (FR-11 to FR-13), one row per thread, with its return time,
	// its state (store/snooze.go), the message id its return alerts for, and
	// whether that return took over the message's arrival from the change
	// feed.
	`CREATE TABLE snoozes (
		thread_id  TEXT PRIMARY KEY,
		return_at  INTEGER NOT NULL,
		state      TEXT NOT NULL,
		message_id TEXT NOT NULL DEFAULT '',
		arrival    INTEGER NOT NULL DEFAULT 0,
		updated_at INTEGER NOT NULL
	) STRICT;`,
	// 6: Bugger reports (FOUNDING.md, follow-up C), numbered in arrival
	// order, one row per Bugger report id, with the file types of its stored
	// screenshots, the Orca task body fixed at intake, and where sending it
	// to Orca stands, including when it was first tried (store/reports.go).
	`CREATE TABLE reports (
		number      INTEGER PRIMARY KEY AUTOINCREMENT,
		bugger_id   TEXT NOT NULL UNIQUE,
		received_at INTEGER NOT NULL,
		screenshots TEXT NOT NULL,
		task        BLOB NOT NULL,
		orca_state  TEXT NOT NULL,
		orca_task   TEXT NOT NULL DEFAULT '',
		attempts    INTEGER NOT NULL DEFAULT 0,
		first_tried_at INTEGER NOT NULL DEFAULT 0,
		next_at     INTEGER NOT NULL
	) STRICT;
	CREATE INDEX reports_pending ON reports (orca_state, next_at);`,
	// 7: the store's event order (SeqKey), so the push-claim prune can tell
	// what came first without reading the wall clock (store/push.go). Each
	// claim records the order it was made at, each snooze the order of its
	// last move. Rows from before have only clock readings, so they take
	// those as their order, and the counter starts at the highest of them
	// and feed.passed_at, so every later poll and move takes a number above
	// them all and every later claim one at least as high. A feed.passed_at
	// no later than the clock now becomes feed.passed_seq on the same scale,
	// so rows from before are pruned exactly as before and later claims wait
	// for a new poll. One ahead of the clock may be the fault this order
	// exists for, so feed.passed_seq is left unset then, and no claim is
	// pruned until the feed finishes a poll begun after this migration.
	`ALTER TABLE push_deliveries ADD COLUMN seq INTEGER NOT NULL DEFAULT 0;
	UPDATE push_deliveries SET seq = claimed_at;
	ALTER TABLE snoozes ADD COLUMN moved_seq INTEGER NOT NULL DEFAULT 0;
	UPDATE snoozes SET moved_seq = updated_at;
	INSERT INTO kv (key, value) VALUES ('store.seq', CAST(max(0,
		COALESCE((SELECT max(claimed_at) FROM push_deliveries), 0),
		COALESCE((SELECT max(updated_at) FROM snoozes), 0),
		COALESCE((SELECT CAST(value AS INTEGER) FROM kv WHERE key = 'feed.passed_at'), 0)) AS TEXT));
	INSERT INTO kv (key, value) SELECT 'feed.passed_seq', value FROM kv
		WHERE key = 'feed.passed_at' AND CAST(value AS INTEGER) <= CAST(strftime('%s', 'now') AS INTEGER);`,
	// 8: a report's screenshots go to Orca as attachments of its task
	// (store/reports.go). attach lists the files sent, by name and SHA-256,
	// fixed at intake like the task body; boundary is the multipart boundary,
	// so every try sends the same bytes. Rows from before keep an empty
	// attach; the reports package decides at start what they send.
	`ALTER TABLE reports ADD COLUMN attach TEXT NOT NULL DEFAULT '';
	ALTER TABLE reports ADD COLUMN boundary TEXT NOT NULL DEFAULT '';
	UPDATE reports SET boundary = 'pillar-' || lower(hex(randomblob(16)));`,
}

// Store is an open database. It is safe for concurrent use.
type Store struct {
	db *sql.DB
}

// Open opens or creates the database at path and applies any migrations it
// lacks.
func Open(ctx context.Context, path string) (*Store, error) {
	// One connection: SQLite allows one writer anyway, and a single
	// connection makes every pragma below apply to every query.
	// The path is made absolute, so the URI below has an empty authority
	// (a relative path's first segment would otherwise be read as a host),
	// then escaped, so a ?, # or % in it names the file rather than starting
	// the query or an escape.
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, fmt.Errorf("store %s: %w", path, err)
	}
	dsn := (&url.URL{Scheme: "file", Path: abs,
		RawQuery: "_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(1)"}).String()
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db}
	if err := s.migrate(ctx); err != nil {
		db.Close()
		return nil, fmt.Errorf("store %s: %w", path, err)
	}
	return s, nil
}

// Close closes the database.
func (s *Store) Close() error { return s.db.Close() }

// Version reports how many migrations the database has applied.
func (s *Store) Version(ctx context.Context) (int, error) {
	var v int
	err := s.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&v)
	return v, err
}

func (s *Store) migrate(ctx context.Context) error {
	v, err := s.Version(ctx)
	if err != nil {
		return err
	}
	if v > len(migrations) {
		return fmt.Errorf("database is at version %d, newer than this build's %d", v, len(migrations))
	}
	for ; v < len(migrations); v++ {
		tx, err := s.db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, migrations[v]); err != nil {
			tx.Rollback()
			return fmt.Errorf("migration %d: %w", v+1, err)
		}
		// PRAGMA takes no bound parameters; v is our own integer.
		if _, err := tx.ExecContext(ctx, fmt.Sprintf("PRAGMA user_version = %d", v+1)); err != nil {
			tx.Rollback()
			return err
		}
		if err := tx.Commit(); err != nil {
			return err
		}
	}
	return nil
}

// Get returns the value stored under key, and false if there is none.
func (s *Store) Get(ctx context.Context, key string) (string, bool, error) {
	var v string
	err := s.db.QueryRowContext(ctx, "SELECT value FROM kv WHERE key = ?", key).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	return v, err == nil, err
}

// Set stores value under key, replacing any earlier value.
func (s *Store) Set(ctx context.Context, key, value string) error {
	_, err := s.db.ExecContext(ctx,
		"INSERT INTO kv (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value", key, value)
	return err
}

// HistoryIDKey is the kv key of the last Gmail history id the change feed
// has fully handled.
const HistoryIDKey = "gmail.history_id"

// HistoryID returns the stored Gmail history id, and false if there is none.
func (s *Store) HistoryID(ctx context.Context) (string, bool, error) {
	return s.Get(ctx, HistoryIDKey)
}

// SetHistoryID stores the Gmail history id.
func (s *Store) SetHistoryID(ctx context.Context, id string) error {
	return s.Set(ctx, HistoryIDKey, id)
}

// Emitted reports whether the change feed has emitted this message.
func (s *Store) Emitted(ctx context.Context, messageID string) (bool, error) {
	var one int
	err := s.db.QueryRowContext(ctx, "SELECT 1 FROM feed_emitted WHERE message_id = ?", messageID).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

// MarkEmitted records that the change feed emitted this message at t.
func (s *Store) MarkEmitted(ctx context.Context, messageID string, t time.Time) error {
	_, err := s.db.ExecContext(ctx,
		"INSERT INTO feed_emitted (message_id, emitted_at) VALUES (?, ?) ON CONFLICT DO NOTHING", messageID, t.Unix())
	return err
}

// PruneEmitted forgets messages emitted before t.
func (s *Store) PruneEmitted(ctx context.Context, before time.Time) error {
	_, err := s.db.ExecContext(ctx, "DELETE FROM feed_emitted WHERE emitted_at < ?", before.Unix())
	return err
}

// RecordFailure counts one more failed attempt on a message at t and returns
// the new count.
func (s *Store) RecordFailure(ctx context.Context, messageID string, t time.Time) (int, error) {
	var n int
	err := s.db.QueryRowContext(ctx,
		`INSERT INTO feed_failures (message_id, attempts, failed_at) VALUES (?, 1, ?)
		 ON CONFLICT (message_id) DO UPDATE SET attempts = attempts + 1, failed_at = excluded.failed_at
		 RETURNING attempts`, messageID, t.Unix()).Scan(&n)
	return n, err
}

// Skip records that the change feed gave up on a message, for a reason code,
// and forgets its failed attempts.
func (s *Store) Skip(ctx context.Context, messageID, reason string, t time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx,
		"INSERT INTO feed_skipped (message_id, reason, skipped_at) VALUES (?, ?, ?) ON CONFLICT DO NOTHING",
		messageID, reason, t.Unix()); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM feed_failures WHERE message_id = ?", messageID); err != nil {
		return err
	}
	return tx.Commit()
}

// Skipped returns the reason code the change feed skipped this message for,
// and false if it did not.
func (s *Store) Skipped(ctx context.Context, messageID string) (string, bool, error) {
	var r string
	err := s.db.QueryRowContext(ctx, "SELECT reason FROM feed_skipped WHERE message_id = ?", messageID).Scan(&r)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	return r, err == nil, err
}

// PruneFailures forgets failed attempts and skips recorded before t.
func (s *Store) PruneFailures(ctx context.Context, before time.Time) error {
	if _, err := s.db.ExecContext(ctx, "DELETE FROM feed_failures WHERE failed_at < ?", before.Unix()); err != nil {
		return err
	}
	_, err := s.db.ExecContext(ctx, "DELETE FROM feed_skipped WHERE skipped_at < ?", before.Unix())
	return err
}
