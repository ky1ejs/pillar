package store

import (
	"context"
	"database/sql"
	"errors"
	"path"
	"strings"
	"time"
)

// Where a report's Orca task stands, in reports.orca_state.
const (
	// ReportPending: no task is known to exist yet. The sender tries at
	// next_at, always with the same Idempotency-Key and body.
	ReportPending = "pending"
	// ReportSent: Orca answered with the task, in orca_task.
	ReportSent = "sent"
	// ReportFailed: Orca refused the request for good (a 4xx that a retry
	// can't change). Never tried again.
	ReportFailed = "failed"
	// ReportExpired: still pending when the sender's time limit ran out,
	// which is shorter than Orca keeps an Idempotency-Key. Never tried again.
	ReportExpired = "expired"
)

// Report is a stored Bugger report, as the sender needs it. Its typed text
// is only inside Task.
type Report struct {
	Number   int64
	BuggerID string
	Received time.Time
	// Screenshots holds the file extension of each screenshot the intake
	// stored, in order. For a report stored before screenshots went to Orca
	// (migration 8), those are files 1.<ext>, 2.<ext> and so on.
	Screenshots []string
	// Attach lists the screenshots sent to Orca with the task, in order,
	// fixed when the report arrived. Empty for a report with none, and for a
	// report stored before migration 8 until the reports package decides
	// what it sends.
	Attach []Screenshot
	// Task is the JSON of Orca's task part, and Boundary the multipart
	// boundary, both fixed when the report arrived, so every retry sends the
	// same body under the same Idempotency-Key.
	Task     []byte
	Boundary string
	State    string
	OrcaTask string
	Attempts int
	// FirstTried is when the sender first tried it, zero before that.
	FirstTried time.Time
}

// Screenshot is one file in a report's folder that is sent to Orca: its name
// there and the SHA-256 of its bytes, in hex.
type Screenshot struct {
	Name, SHA256 string
}

func encodeAttach(shots []Screenshot) string {
	var parts []string
	for _, s := range shots {
		parts = append(parts, s.Name+"="+s.SHA256)
	}
	return strings.Join(parts, ",")
}

func decodeAttach(s string) []Screenshot {
	var out []Screenshot
	for _, p := range strings.Split(s, ",") {
		if name, sum, ok := strings.Cut(p, "="); ok {
			out = append(out, Screenshot{name, sum})
		}
	}
	return out
}

// ReportByBuggerID returns the number of the report with this Bugger id,
// and false if there is none.
func (s *Store) ReportByBuggerID(ctx context.Context, buggerID string) (int64, bool, error) {
	var n int64
	err := s.db.QueryRowContext(ctx, "SELECT number FROM reports WHERE bugger_id = ?", buggerID).Scan(&n)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, false, nil
	}
	return n, err == nil, err
}

// NewReport is a report as the intake stores it: its Bugger id, the
// screenshots to send with its task, in order, and its multipart boundary.
type NewReport struct {
	BuggerID    string
	Screenshots []Screenshot
	Boundary    string
}

// AddReport stores a report in one transaction: it assigns the next number,
// asks task for the Orca task body that names it, and calls place to move
// the screenshots into that number's folder. place runs last, so a failure
// anywhere stores nothing; if place itself fails it must leave no folder.
// A report whose Bugger id is already stored is not stored again: AddReport
// returns its number and true, and calls neither function.
func (s *Store) AddReport(ctx context.Context, r NewReport, t time.Time,
	task func(number int64) ([]byte, error), place func(number int64) error) (int64, bool, error) {
	buggerID := r.BuggerID
	var exts []string
	for _, sh := range r.Screenshots {
		exts = append(exts, path.Ext(sh.Name)[1:])
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, false, err
	}
	defer tx.Rollback()
	var n int64
	err = tx.QueryRowContext(ctx, "SELECT number FROM reports WHERE bugger_id = ?", buggerID).Scan(&n)
	if err == nil {
		return n, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return 0, false, err
	}
	err = tx.QueryRowContext(ctx,
		`INSERT INTO reports (bugger_id, received_at, screenshots, attach, boundary, task, orca_state, next_at)
		 VALUES (?, ?, ?, ?, ?, x'', ?, ?) RETURNING number`,
		buggerID, t.Unix(), strings.Join(exts, ","), encodeAttach(r.Screenshots), r.Boundary, ReportPending,
		t.Unix()).Scan(&n)
	if err != nil {
		return 0, false, err
	}
	body, err := task(n)
	if err != nil {
		return 0, false, err
	}
	if _, err := tx.ExecContext(ctx, "UPDATE reports SET task = ? WHERE number = ?", body, n); err != nil {
		return 0, false, err
	}
	if err := place(n); err != nil {
		return 0, false, err
	}
	return n, false, tx.Commit()
}

const reportColumns = "number, bugger_id, received_at, screenshots, attach, boundary, task, orca_state, orca_task, " +
	"attempts, first_tried_at"

func scanReport(row interface{ Scan(...any) error }) (Report, error) {
	var r Report
	var received, firstTried int64
	var shots, attach string
	err := row.Scan(&r.Number, &r.BuggerID, &received, &shots, &attach, &r.Boundary, &r.Task, &r.State, &r.OrcaTask,
		&r.Attempts, &firstTried)
	r.Attach = decodeAttach(attach)
	r.Received = time.Unix(received, 0)
	if firstTried != 0 {
		r.FirstTried = time.Unix(firstTried, 0)
	}
	if shots != "" {
		r.Screenshots = strings.Split(shots, ",")
	}
	return r, err
}

// Report returns the report with this number, and false if there is none.
func (s *Store) Report(ctx context.Context, number int64) (Report, bool, error) {
	r, err := scanReport(s.db.QueryRowContext(ctx, "SELECT "+reportColumns+" FROM reports WHERE number = ?", number))
	if errors.Is(err, sql.ErrNoRows) {
		return Report{}, false, nil
	}
	return r, err == nil, err
}

// UndecidedReports returns the pending reports stored before migration 8
// with screenshots whose Idempotency-Key Orca has never recorded: they list
// screenshots but attach none yet, and their 7 days haven't started. The
// sender starts the 7 days before every request and takes the start back
// only after an answer Orca gives before it reads the key (401, 403, 404,
// 429), so first_tried_at = 0 means never tried, or tried only under such
// answers.
func (s *Store) UndecidedReports(ctx context.Context) ([]Report, error) {
	return s.reports(ctx, "SELECT "+reportColumns+
		" FROM reports WHERE orca_state = ? AND first_tried_at = 0 AND attach = '' AND screenshots != '' ORDER BY number",
		ReportPending)
}

// AttachToReport replaces an undecided pending report's task body and sets
// the screenshots it sends, and false if Orca may have recorded its key or
// it was settled in the meantime. screenshots becomes the extensions of shots, so the report
// is decided whether shots is empty or not.
func (s *Store) AttachToReport(ctx context.Context, number int64, task []byte, shots []Screenshot) (bool, error) {
	var exts []string
	for _, sh := range shots {
		exts = append(exts, path.Ext(sh.Name)[1:])
	}
	res, err := s.db.ExecContext(ctx,
		`UPDATE reports SET task = ?, attach = ?, screenshots = ?
		 WHERE number = ? AND orca_state = ? AND first_tried_at = 0 AND attach = ''`,
		task, encodeAttach(shots), strings.Join(exts, ","), number, ReportPending)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

func (s *Store) reports(ctx context.Context, query string, args ...any) ([]Report, error) {
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Report
	for rows.Next() {
		r, err := scanReport(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// DueReports returns the pending reports whose next try is at or before t,
// oldest first.
func (s *Store) DueReports(ctx context.Context, t time.Time) ([]Report, error) {
	return s.reports(ctx,
		"SELECT "+reportColumns+" FROM reports WHERE orca_state = ? AND next_at <= ? ORDER BY number",
		ReportPending, t.Unix())
}

// NextReportAt returns when the earliest pending report is next due, and
// false if none is pending.
func (s *Store) NextReportAt(ctx context.Context) (time.Time, bool, error) {
	var at sql.NullInt64
	err := s.db.QueryRowContext(ctx, "SELECT MIN(next_at) FROM reports WHERE orca_state = ?", ReportPending).Scan(&at)
	if err != nil || !at.Valid {
		return time.Time{}, false, err
	}
	return time.Unix(at.Int64, 0), true, nil
}

// StartReportAttempt counts one more try at sending a report at t, records
// t as its first try if it is one, and returns the new count. The sender
// calls it before each request, so a crash mid-request still counts the try
// and has started the report's expiry.
func (s *Store) StartReportAttempt(ctx context.Context, number int64, t time.Time) (int, error) {
	var n int
	err := s.db.QueryRowContext(ctx,
		`UPDATE reports SET attempts = attempts + 1,
		 first_tried_at = CASE first_tried_at WHEN 0 THEN ? ELSE first_tried_at END
		 WHERE number = ? RETURNING attempts`, t.Unix(), number).Scan(&n)
	return n, err
}

// ClearFirstTry forgets a report's first try, for a first try Orca refused
// before it could use the report's Idempotency-Key.
func (s *Store) ClearFirstTry(ctx context.Context, number int64) error {
	_, err := s.db.ExecContext(ctx, "UPDATE reports SET first_tried_at = 0 WHERE number = ?", number)
	return err
}

// ReserveReportNumbers makes sure no report is numbered n or below from now
// on: the reports folder records the highest number a database since
// replaced assigned, which a fresh database would assign again. It returns
// the highest number now reserved or assigned, n or the database's own.
func (s *Store) ReserveReportNumbers(ctx context.Context, n int64) (int64, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	var seq int64
	err = tx.QueryRowContext(ctx, "SELECT seq FROM sqlite_sequence WHERE name = 'reports'").Scan(&seq)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		seq, err = 0, nil
		if n > 0 {
			_, err = tx.ExecContext(ctx, "INSERT INTO sqlite_sequence (name, seq) VALUES ('reports', ?)", n)
		}
	case err == nil && seq < n:
		_, err = tx.ExecContext(ctx, "UPDATE sqlite_sequence SET seq = ? WHERE name = 'reports'", n)
	}
	if err != nil {
		return 0, err
	}
	return max(seq, n), tx.Commit()
}

// SettleReport records where a pending report's task stands: state, the
// task's display id once sent, and when to try again while pending.
func (s *Store) SettleReport(ctx context.Context, number int64, state, orcaTask string, next time.Time) error {
	_, err := s.db.ExecContext(ctx,
		"UPDATE reports SET orca_state = ?, orca_task = ?, next_at = ? WHERE number = ? AND orca_state = ?",
		state, orcaTask, next.Unix(), number, ReportPending)
	return err
}
