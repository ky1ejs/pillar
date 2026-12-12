package reports

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/orca"
	"github.com/ky1ejs/pillar/service/internal/orca/orcatest"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// storeReport receives one report from Bugger's request.
func (f *fixture) storeReport(t *testing.T, id string) int64 {
	t.Helper()
	rc, err := f.in.Receive(context.Background(), reader(buggerRequest(id, typedText, []attachment{
		{"AE6CAF7A-640B-47E7-894B-060D23DC4FFC", "s.png", "image/png", pngBytes(t)}})))
	if err != nil {
		t.Fatal(err)
	}
	return rc.Number
}

func (f *fixture) sender(fake *orcatest.Server, timeout time.Duration) *Sender {
	hc := fake.Client()
	hc.Timeout = timeout
	return NewSender(f.st, orca.New(hc, fake.URL, orcatest.Key), f.in, f.logs.logger(), f.clock.Now)
}

func (f *fixture) report(t *testing.T, n int64) store.Report {
	t.Helper()
	r, ok, err := f.st.Report(context.Background(), n)
	if err != nil || !ok {
		t.Fatalf("report %d: %v %v", n, ok, err)
	}
	return r
}

func TestSendsOneTaskPerReport(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	n := f.storeReport(t, buggerID)
	s := f.sender(fake, time.Second)

	s.sendDue(context.Background())
	s.sendDue(context.Background()) // nothing is due any more

	tasks := fake.Tasks()
	if len(tasks) != 1 || fake.Requests() != 1 {
		t.Fatalf("tasks %d, requests %d; want 1 and 1", len(tasks), fake.Requests())
	}
	if tasks[0].Title != "Bugger report 1" || !strings.Contains(tasks[0].Description, typedText) ||
		tasks[0].IdempotencyKey != "pillar-report-1-"+strings.ToLower(buggerID) {
		t.Errorf("task = %+v", tasks[0])
	}
	if r := f.report(t, n); r.State != store.ReportSent || r.OrcaTask != "BUG-1" || r.Attempts != 1 {
		t.Errorf("report = %s %q after %d attempts", r.State, r.OrcaTask, r.Attempts)
	}
	logs := f.logs.String()
	if strings.Contains(logs, "froze") || strings.Contains(logs, orcatest.Key) || !strings.Contains(logs, `"task":"BUG-1"`) {
		t.Errorf("logs:\n%s", logs)
	}
}

// Orca makes the task, but its answer never arrives before the client gives
// up. The retry carries the same Idempotency-Key and body, so Orca answers
// with the task it made: one task, not two.
func TestRetryAfterATimeoutMakesNoSecondTask(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	fake.Script(orcatest.Step{Hang: 5 * time.Second})
	n := f.storeReport(t, buggerID)
	s := f.sender(fake, 200*time.Millisecond)

	s.sendDue(context.Background())
	if r := f.report(t, n); r.State != store.ReportPending || r.Attempts != 1 {
		t.Fatalf("after the timeout: %s after %d attempts", r.State, r.Attempts)
	}
	if len(fake.Tasks()) != 1 {
		t.Fatalf("fake made %d tasks on the first request", len(fake.Tasks()))
	}
	// Not due again until the backoff has passed.
	s.sendDue(context.Background())
	if fake.Requests() != 1 {
		t.Fatalf("retried before the backoff: %d requests", fake.Requests())
	}
	f.clock.Add(firstRetry)
	s.sendDue(context.Background())

	if got := len(fake.Tasks()); got != 1 || fake.Requests() != 2 {
		t.Fatalf("tasks %d, requests %d; want 1 and 2", got, fake.Requests())
	}
	if r := f.report(t, n); r.State != store.ReportSent || r.OrcaTask != "BUG-1" || r.Attempts != 2 {
		t.Errorf("report = %s %q after %d attempts", r.State, r.OrcaTask, r.Attempts)
	}
}

func TestBackoffPerReportPauseOnOutageAndRefusals(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	first := f.storeReport(t, buggerID)
	second := f.storeReport(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9")
	s := f.sender(fake, time.Second)

	// A 503 is about this report: it waits alone, and the second is sent.
	fake.Script(orcatest.Step{Status: 503})
	s.sendDue(context.Background())
	if fake.Requests() != 2 || f.report(t, second).State != store.ReportSent {
		t.Fatalf("requests %d after a 503; the second report was held back", fake.Requests())
	}
	// Its wait doubles with each failure.
	f.clock.Add(firstRetry)
	fake.Script(orcatest.Step{Status: 503})
	s.sendDue(context.Background())
	f.clock.Add(firstRetry)
	s.sendDue(context.Background())
	if fake.Requests() != 3 {
		t.Fatalf("requests %d; want the doubled wait honoured", fake.Requests())
	}
	// A 429 is about Orca as a whole; a Retry-After longer than the backoff wins.
	f.clock.Add(firstRetry)
	fake.Script(orcatest.Step{Status: 429, RetryAfter: "120"})
	s.sendDue(context.Background())
	f.clock.Add(2 * firstRetry)
	s.sendDue(context.Background())
	if fake.Requests() != 4 {
		t.Fatalf("requests %d; want the Retry-After honoured\n%s", fake.Requests(), f.logs.String())
	}
	f.clock.Add(2 * time.Minute)
	// A 400 is final.
	fake.Script(orcatest.Step{Status: 400})
	s.sendDue(context.Background())
	if r := f.report(t, first); r.State != store.ReportFailed || r.Attempts != 4 {
		t.Errorf("first = %s after %d attempts", r.State, r.Attempts)
	}
	f.clock.Add(time.Hour)
	s.sendDue(context.Background())
	if fake.Requests() != 5 {
		t.Errorf("requests %d; a failed report was tried again", fake.Requests())
	}
}

// The 7 days run from the first try, since only a try uses the key: a
// report tried for 7 days with no answer is given up, well inside Orca's 30.
func TestGivesUpWellBeforeOrcaForgetsTheKey(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	n := f.storeReport(t, buggerID)
	f.clock.Add(2 * MaxAge) // stored long before any try
	fake.FailKey(IdempotencyKey(n, strings.ToLower(buggerID)), 503)
	s := f.sender(fake, time.Second)
	s.sendDue(context.Background())
	if r := f.report(t, n); r.State != store.ReportPending || fake.Requests() != 1 {
		t.Fatalf("first try: %s, %d requests", r.State, fake.Requests())
	}
	f.clock.Add(MaxAge - time.Second)
	s.sendDue(context.Background())
	if r := f.report(t, n); r.State != store.ReportPending {
		t.Fatalf("within 7 days of the first try: %s", r.State)
	}
	requests := fake.Requests()
	f.clock.Add(time.Minute) // past the 7 days, and the report's backoff
	s.sendDue(context.Background())
	if r := f.report(t, n); r.State != store.ReportExpired || fake.Requests() != requests {
		t.Errorf("after 7 days of tries: %s, %d more requests", r.State, fake.Requests()-requests)
	}
}

// A report stored while no key was set is sent when a key comes, however
// long after.
func TestAReportStoredLongBeforeAKeyIsStillSent(t *testing.T) {
	f := newFixture(t)
	n := f.storeReport(t, buggerID)
	f.clock.Add(8 * 24 * time.Hour)
	fake := orcatest.New(t)
	f.sender(fake, time.Second).sendDue(context.Background())
	if r := f.report(t, n); r.State != store.ReportSent || len(fake.Tasks()) != 1 {
		t.Errorf("report = %s, %d tasks", r.State, len(fake.Tasks()))
	}
}

// With no API key, reports are only stored. A later start with a key sends
// them.
func TestReportsStoredWithoutAKeyAreSentOnALaterStart(t *testing.T) {
	f := newFixture(t)
	n := f.storeReport(t, buggerID) // f.in has no Wake: Orca intake is off
	f.clock.Add(time.Hour)

	fake := orcatest.New(t)
	s := f.sender(fake, time.Second)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { s.Run(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	deadline := time.Now().Add(5 * time.Second)
	for f.report(t, n).State != store.ReportSent {
		if time.Now().After(deadline) {
			t.Fatal("the stored report was never sent")
		}
		time.Sleep(10 * time.Millisecond)
	}
	// A report arriving now wakes the running sender.
	f.in.Wake = s.Wake
	m := f.storeReport(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9")
	for f.report(t, m).State != store.ReportSent {
		if time.Now().After(deadline) {
			t.Fatal("the new report was never sent")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if len(fake.Tasks()) != 2 {
		t.Errorf("tasks = %d, want 2", len(fake.Tasks()))
	}
}

// A report Orca fails every time, here a 500, backs off alone: the reports
// after it are still sent.
func TestAReportOrcaAlwaysFailsDoesNotHoldBackOthers(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	first := f.storeReport(t, buggerID)
	second := f.storeReport(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9")
	fake.FailKey(IdempotencyKey(first, strings.ToLower(buggerID)), 500)
	s := f.sender(fake, time.Second)

	s.sendDue(context.Background())
	if r := f.report(t, second); r.State != store.ReportSent {
		t.Fatalf("second = %s after the first failed", r.State)
	}
	third := f.storeReport(t, "39DE9A9B-DB9A-4B3A-A716-AA58EB9649B9")
	f.clock.Add(firstRetry)
	s.sendDue(context.Background())
	if r := f.report(t, third); r.State != store.ReportSent {
		t.Fatalf("third = %s", r.State)
	}
	if r := f.report(t, first); r.State != store.ReportPending || r.Attempts != 2 {
		t.Errorf("first = %s after %d attempts", r.State, r.Attempts)
	}
}

// A failure about Orca as a whole, here no answer at all, pauses every
// report, so a down Orca isn't asked once per waiting report.
func TestAnOutagePausesEveryReport(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	f.storeReport(t, buggerID)
	second := f.storeReport(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9")
	fake.Script(orcatest.Step{Status: 429, RetryAfter: "60"})
	s := f.sender(fake, time.Second)
	s.sendDue(context.Background())
	if fake.Requests() != 1 || f.report(t, second).Attempts != 0 {
		t.Fatalf("requests %d; the second report was tried during the pause", fake.Requests())
	}
	f.clock.Add(time.Minute)
	s.sendDue(context.Background())
	if r := f.report(t, second); r.State != store.ReportSent {
		t.Errorf("second = %s after the pause", r.State)
	}
}

// Orca refuses a wrong key before it looks at the Idempotency-Key, so such a
// try never used the key and must not start the 7 days: after a restart with
// the right key, the report still goes.
func TestTriesUnderAWrongKeyNeverStartTheExpiry(t *testing.T) {
	f := newFixture(t)
	n := f.storeReport(t, buggerID)
	fake := orcatest.New(t)
	hc := fake.Client()
	wrong := NewSender(f.st, orca.New(hc, fake.URL, "orca_wrong"), f.in, f.logs.logger(), f.clock.Now)
	for range 3 {
		wrong.sendDue(context.Background())
		f.clock.Add(4 * 24 * time.Hour)
	}
	if r := f.report(t, n); r.State != store.ReportPending || r.Attempts != 3 || !r.FirstTried.IsZero() {
		t.Fatalf("after 12 days of a wrong key: %s, %d attempts, first tried %v", r.State, r.Attempts, r.FirstTried)
	}
	f.sender(fake, time.Second).sendDue(context.Background())
	if r := f.report(t, n); r.State != store.ReportSent || len(fake.Tasks()) != 1 {
		t.Errorf("with the right key: %s, %d tasks", r.State, len(fake.Tasks()))
	}
}

// Every outcome of a try, against what happens to the report and its
// screenshot. docs/service.md ("Delivery") holds the same table. The first
// report has one screenshot unless noShots.
func TestEveryOutcomeOfATry(t *testing.T) {
	for _, tc := range []struct {
		name      string
		step      orcatest.Step
		timeout   bool
		state     string
		clock     bool // the 7 days have started
		pausesAll bool
		noShots   bool
		// setup makes the outcome happen for real, in place of step.
		setup func(t *testing.T, f *fixture, fake *orcatest.Server)
	}{
		{name: "201", state: store.ReportSent, clock: true},
		{name: "no answer: timeout, without screenshots", step: orcatest.Step{Hang: 5 * time.Second}, timeout: true,
			state: store.ReportPending, clock: true, pausesAll: true, noShots: true},
		{name: "no answer: timeout, with screenshots", step: orcatest.Step{Hang: 5 * time.Second}, timeout: true,
			state: store.ReportPending, clock: true},
		{name: "no answer: an upload too slow, with screenshots", step: orcatest.Step{ReadDelay: 5 * time.Second},
			timeout: true, state: store.ReportPending, clock: true},
		{name: "2xx without a task", step: orcatest.Step{Status: 200}, state: store.ReportPending, clock: true, pausesAll: true},
		{name: "401", step: orcatest.Step{Status: 401}, state: store.ReportPending, pausesAll: true},
		{name: "403", step: orcatest.Step{Status: 403}, state: store.ReportPending, pausesAll: true},
		{name: "404", step: orcatest.Step{Status: 404}, state: store.ReportPending, pausesAll: true},
		{name: "429", step: orcatest.Step{Status: 429, RetryAfter: "30"}, state: store.ReportPending, pausesAll: true},
		{name: "408", step: orcatest.Step{Status: 408}, state: store.ReportPending, clock: true},
		{name: "409", step: orcatest.Step{Status: 409}, state: store.ReportPending, clock: true},
		{name: "500", step: orcatest.Step{Status: 500}, state: store.ReportPending, clock: true},
		{name: "503", step: orcatest.Step{Status: 503}, state: store.ReportPending, clock: true},
		{name: "503 storage_unavailable", state: store.ReportPending,
			setup: func(t *testing.T, f *fixture, fake *orcatest.Server) { fake.NoStorage(true) }},
		{name: "400: a bad task", step: orcatest.Step{Status: 400, Code: "invalid_request"}, state: store.ReportFailed, clock: true},
		{name: "400: a bad attachment", state: store.ReportFailed, clock: true,
			setup: func(t *testing.T, f *fixture, fake *orcatest.Server) {
				// A stored screenshot whose bytes lack the PNG signature, with
				// its SHA-256 to match, so the sender sends it and Orca
				// refuses it as it would.
				fake.ExpectRefusals()
				bad := []byte("not a png at all")
				os.WriteFile(filepath.Join(f.dir, "1", "1.png"), bad, 0o600)
				sum := sha256.Sum256(bad)
				f.exec(t, "UPDATE reports SET attach = ? WHERE number = 1", "1.png="+hex.EncodeToString(sum[:]))
			}},
		{name: "410", step: orcatest.Step{Status: 410}, state: store.ReportFailed, clock: true},
		{name: "411", step: orcatest.Step{Status: 411}, state: store.ReportFailed, clock: true},
		{name: "413", step: orcatest.Step{Status: 413, Code: "payload_too_large"}, state: store.ReportFailed, clock: true},
		{name: "415", step: orcatest.Step{Status: 415}, state: store.ReportFailed, clock: true},
		{name: "422", step: orcatest.Step{Status: 422, Code: "idempotency_key_reused"}, state: store.ReportFailed, clock: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFixture(t)
			fake := orcatest.New(t)
			first := f.storeReport(t, buggerID)
			if tc.noShots {
				f = newFixture(t)
				first = f.receive(t, buggerID, nil).Number
			}
			second := f.receive(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9", nil).Number
			if tc.setup != nil {
				tc.setup(t, f, fake)
			} else {
				fake.Script(tc.step)
			}
			timeout := time.Second
			if tc.timeout {
				timeout = 100 * time.Millisecond
			}
			s := f.sender(fake, timeout)
			s.sendDue(context.Background())

			r := f.report(t, first)
			if r.State != tc.state || r.Attempts != 1 {
				t.Errorf("state %s after %d attempts, want %s after 1", r.State, r.Attempts, tc.state)
			}
			if started := !r.FirstTried.IsZero(); started != tc.clock {
				t.Errorf("expiry started = %v, want %v", started, tc.clock)
			}
			tried := f.report(t, second).Attempts > 0
			if tried == tc.pausesAll {
				t.Errorf("second report tried = %v; the sender should pause all = %v", tried, tc.pausesAll)
			}
			if !s.pausedUntil.IsZero() != tc.pausesAll {
				t.Errorf("paused until %v", s.pausedUntil)
			}
			if tc.step.RetryAfter != "" && s.pausedUntil.Sub(f.clock.Now()) != 30*time.Second {
				t.Errorf("pause = %v, want the Retry-After", s.pausedUntil.Sub(f.clock.Now()))
			}
			// A report that waits alone is due again after its own first wait.
			if tc.state == store.ReportPending && !tc.pausesAll {
				if next, ok, _ := f.st.NextReportAt(context.Background()); !ok || next.Sub(f.clock.Now()) != firstRetry {
					t.Errorf("next try in %v, want %v", next.Sub(f.clock.Now()), firstRetry)
				}
			}
			// The screenshot stays while the report waits, and is deleted
			// once it ends.
			if !tc.noShots {
				kept := dirNames(t, filepath.Join(f.dir, "1")) != ""
				if want := tc.state == store.ReportPending; kept != want {
					t.Errorf("screenshot kept = %v, want %v", kept, want)
				}
			}
		})
	}
}

// exec runs a statement on the fixture's database file, for a test to put a
// report in a state the service wouldn't.
func (f *fixture) exec(t *testing.T, query string, args ...any) {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(filepath.Dir(f.dir), "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(query, args...); err != nil {
		t.Fatal(err)
	}
}

// A report's own wait counts only its own 408, 409 and 5xx tries in a row,
// not the tries that paused every report: after a wrong key is fixed, its
// first 503 waits 5 seconds, not an hour.
func TestAReportsBackoffCountsOnlyItsOwnFailures(t *testing.T) {
	f := newFixture(t)
	fake := orcatest.New(t)
	f.storeReport(t, buggerID)
	s := f.sender(fake, time.Second)
	ctx := context.Background()
	for range 12 {
		fake.Script(orcatest.Step{Status: 401})
		s.sendDue(ctx)
		f.clock.Add(2 * time.Hour)
	}
	nextIn := func() time.Duration {
		next, ok, err := f.st.NextReportAt(ctx)
		if err != nil || !ok {
			t.Fatalf("next report: %v %v", ok, err)
		}
		return next.Sub(f.clock.Now())
	}
	fake.Script(orcatest.Step{Status: 503})
	s.sendDue(ctx)
	if got := nextIn(); got != firstRetry {
		t.Fatalf("first 503 after 12 refused tries waits %v, want %v", got, firstRetry)
	}
	// Its own failures still double, and a 401 between them neither resets
	// nor advances that count.
	f.clock.Add(firstRetry)
	fake.Script(orcatest.Step{Status: 401})
	s.sendDue(ctx)
	f.clock.Add(2 * time.Hour)
	fake.Script(orcatest.Step{Status: 503})
	s.sendDue(ctx)
	if got := nextIn(); got != 2*firstRetry {
		t.Fatalf("second 503 waits %v, want %v", got, 2*firstRetry)
	}
	// A restart forgets the count: the first 503 after it waits 5 seconds.
	f.clock.Add(2 * firstRetry)
	s = f.sender(fake, time.Second)
	fake.Script(orcatest.Step{Status: 503})
	s.sendDue(ctx)
	if got := nextIn(); got != firstRetry {
		t.Fatalf("first 503 after a restart waits %v, want %v", got, firstRetry)
	}
}
