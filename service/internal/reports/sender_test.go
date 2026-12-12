package reports

import (
	"context"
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
	return NewSender(f.st, orca.New(hc, fake.URL, orcatest.Key), f.logs.logger(), f.clock.Now)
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
