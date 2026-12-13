package reports

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/orca/orcatest"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// This file covers what the start reads from the reports folder, in every
// state an older build or damage can leave it: missing, empty, garbled,
// unreadable, or the wrong type. In each the service starts and keeps its
// rules. docs/service.md ("What the start does with what it finds") lists
// the same cases.

// unreadable makes path mode 000 for the test, and skips the test where
// that doesn't stop reads (as root).
func unreadable(t *testing.T, path string) {
	t.Helper()
	if os.Geteuid() == 0 {
		t.Skip("root reads mode 000 files")
	}
	if err := os.Chmod(path, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(path, 0o700) })
}

// restarted is a new intake on the fixture's folder and database, after a
// Clean that must not fail.
func (f *fixture) restart(t *testing.T) {
	t.Helper()
	f.in = &Intake{Dir: f.dir, Store: f.st, Log: f.logs.logger(), Now: f.clock.Now}
	if err := f.in.Clean(context.Background()); err != nil {
		t.Fatalf("the start failed: %v", err)
	}
}

// endBoth stores two reports, the first with a screenshot, and records both
// as sent without deleting anything, as a build before left them.
func (f *fixture) endedReports(t *testing.T) {
	t.Helper()
	f.receive(t, buggerID, shots(t, 1))
	f.receive(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9", nil)
	for _, n := range []int64{1, 2} {
		if err := f.st.SettleReport(context.Background(), n, store.ReportSent, "BUG-1", f.clock.Now()); err != nil {
			t.Fatal(err)
		}
	}
}

// freshNumber is the number a fresh database on the fixture's reports
// folder gives its first report.
func (f *fixture) freshNumber(t *testing.T) int64 {
	t.Helper()
	fresh := newFixture(t)
	fresh.in.Dir = f.dir
	if err := fresh.in.Clean(context.Background()); err != nil {
		t.Fatal(err)
	}
	return fresh.receive(t, "59DE9A9B-DB9A-4B3A-A716-AA58EB9649B9", nil).Number
}

// The reports folder itself.
func TestTheStartWithABadReportsFolder(t *testing.T) {
	t.Run("empty", func(t *testing.T) {
		f := newFixture(t)
		os.MkdirAll(f.dir, 0o700)
		f.restart(t)
		if n := f.receive(t, buggerID, nil).Number; n != 1 {
			t.Errorf("number = %d", n)
		}
	})
	t.Run("unreadable", func(t *testing.T) {
		f := newFixture(t)
		f.endedReports(t)
		unreadable(t, f.dir)
		f.restart(t)
		if !strings.Contains(f.logs.String(), "the reports folder can't be read") {
			t.Errorf("logs:\n%s", f.logs.String())
		}
		// New reports fail to store, as a store error, until it's fixed;
		// nothing in it was deleted.
		if _, err := f.in.Receive(context.Background(), reader(buggerRequest("39DE9A9B-DB9A-4B3A-A716-AA58EB9649B9", "x", nil))); err == nil {
			t.Error("a report was stored in an unreadable folder")
		}
		os.Chmod(f.dir, 0o700)
		if got := dirNames(t, f.dir); got != "1 2 numbered" {
			t.Errorf("folder holds %s", got)
		}
		noLeaks(t, f.logs.String())
	})
	t.Run("a file", func(t *testing.T) {
		f := newFixture(t)
		os.WriteFile(f.dir, []byte("x"), 0o600)
		f.restart(t)
		var refused *Refused
		if _, err := f.in.Receive(context.Background(), reader(buggerRequest(buggerID, "x", nil))); err == nil ||
			errors.As(err, &refused) {
			t.Errorf("receive = %v, want a store error", err)
		}
	})
}

// The record of the highest number, numbered.
func TestTheStartWithABadNumberRecord(t *testing.T) {
	for _, tc := range []struct {
		name  string
		make  func(t *testing.T, path string)
		kept  string // what the folder holds after the start
		after string // the record afterwards
	}{
		{"empty", func(t *testing.T, p string) { os.WriteFile(p, nil, 0o600) }, "numbered", "2\n"},
		{"garbled", func(t *testing.T, p string) { os.WriteFile(p, []byte("\x00\xffx"), 0o600) }, "numbered", "2\n"},
		{"negative", func(t *testing.T, p string) { os.WriteFile(p, []byte("-4\n"), 0o600) }, "numbered", "2\n"},
		{"unreadable", func(t *testing.T, p string) { os.WriteFile(p, []byte("2\n"), 0o600); unreadable(t, p) }, "numbered", "2\n"},
		// A folder in its place can't be replaced: the ended reports'
		// folders are kept, emptied, as the record of their numbers.
		{"a folder", func(t *testing.T, p string) {
			os.Remove(p)
			os.MkdirAll(filepath.Join(p, "x"), 0o700)
		}, "1 2 numbered", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFixture(t)
			f.endedReports(t)
			record := filepath.Join(f.dir, numberedFile)
			tc.make(t, record)
			f.restart(t)
			if got := dirNames(t, f.dir); got != tc.kept {
				t.Errorf("folder holds %q, want %q", got, tc.kept)
			}
			if files := reportFiles(t, f.dir); files != 0 {
				t.Errorf("%d screenshot files of ended reports left", files)
			}
			if tc.after != "" {
				if b, _ := os.ReadFile(record); string(b) != tc.after {
					t.Errorf("record = %q, want %q", b, tc.after)
				}
			}
			if !strings.Contains(f.logs.String(), "record of the highest report number is damaged") {
				t.Errorf("logs:\n%s", f.logs.String())
			}
			noLeaks(t, f.logs.String())
			// The numbering guarantee holds: a fresh database numbers after 2.
			if n := f.freshNumber(t); n != 3 {
				t.Errorf("a fresh database's first number = %d, want 3", n)
			}
		})
	}
}

// reportFiles counts the files in the report folders (the folders named
// for a number) under dir.
func reportFiles(t *testing.T, dir string) int {
	t.Helper()
	entries, _ := os.ReadDir(dir)
	files := 0
	for _, e := range entries {
		if !e.IsDir() || e.Name() == numberedFile || strings.HasPrefix(e.Name(), ".") {
			continue
		}
		n, _, err := folderSize(filepath.Join(dir, e.Name()))
		if err != nil {
			t.Fatal(err)
		}
		files += n
	}
	return files
}

// While the record can't be written, a report that ends keeps its folder,
// emptied, as the record of its number: none of its screenshots stays. New
// reports are still taken, and the caps still let it go.
func TestARecordThatCantBeWrittenKeepsFoldersDuringARun(t *testing.T) {
	f := newFixture(t)
	os.MkdirAll(filepath.Join(f.dir, numberedFile, "x"), 0o700)
	f.restart(t)
	f.in.MaxReports = 1
	f.receive(t, buggerID, shots(t, 1))
	fake := orcatest.New(t)
	f.sender(fake, time.Second).sendDue(context.Background())
	if r := f.report(t, 1); r.State != store.ReportSent {
		t.Fatalf("report = %s", r.State)
	}
	if got := dirNames(t, f.dir); got != "1 numbered" {
		t.Errorf("folder holds %s", got)
	}
	if got := dirNames(t, filepath.Join(f.dir, "1")); got != "" {
		t.Errorf("the sent report's folder holds %s", got)
	}
	if !strings.Contains(f.logs.String(), "kept its folder, emptied") {
		t.Errorf("logs:\n%s", f.logs.String())
	}
	noLeaks(t, f.logs.String())
	if strings.Contains(f.logs.String(), f.dir) {
		t.Errorf("the logs hold a path:\n%s", f.logs.String())
	}
	f.receive(t, "29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9", nil) // the sent report no longer counts
	if n := f.freshNumber(t); n != 3 {
		t.Errorf("a fresh database's first number = %d, want 3", n)
	}
}

// The review's case: with the record unwritable, reports keep coming and
// being sent, under a byte cap of two screenshots. No sent report's
// screenshot stays on disk, during the run or after a restart, so what is
// on disk stays within the caps, and the numbering still holds.
func TestARecordThatCantBeWrittenKeepsNoScreenshots(t *testing.T) {
	f := newFixture(t)
	os.MkdirAll(filepath.Join(f.dir, numberedFile, "x"), 0o700)
	f.restart(t)
	one := int64(len(shots(t, 1)[0].data))
	fake := orcatest.New(t)
	for i := range 10 {
		f.in.MaxBytes = 2 * one
		f.receive(t, fmt.Sprintf("%08X-DB9A-4B3A-A716-AA58EB9649B9", i), shots(t, 1))
		f.sender(fake, time.Second).sendDue(context.Background())
		if files := reportFiles(t, f.dir); files != 0 {
			t.Fatalf("after report %d: %d screenshot files on disk", i+1, files)
		}
	}
	if len(fake.Tasks()) != 10 {
		t.Fatalf("%d tasks", len(fake.Tasks()))
	}
	f.restart(t)
	if got := dirNames(t, f.dir); got != "1 10 2 3 4 5 6 7 8 9 numbered" {
		t.Errorf("folder holds %s", got)
	}
	if files := reportFiles(t, f.dir); files != 0 {
		t.Errorf("after a restart: %d screenshot files on disk", files)
	}
	if n := f.freshNumber(t); n != 11 {
		t.Errorf("a fresh database's first number = %d, want 11", n)
	}
}

// Leftovers of an interrupted upload or record write.
func TestTheStartWithLeftovers(t *testing.T) {
	f := newFixture(t)
	f.receive(t, buggerID, nil)
	os.WriteFile(filepath.Join(f.dir, incomingPrefix+"file"), []byte("x"), 0o600)
	os.MkdirAll(filepath.Join(f.dir, "."+numberedFile+"-dir"), 0o700)
	stuck := filepath.Join(f.dir, incomingPrefix+"stuck")
	os.MkdirAll(stuck, 0o700)
	os.WriteFile(filepath.Join(stuck, "1.png"), pngBytes(t), 0o600)
	unreadable(t, stuck)
	f.restart(t)
	if got := dirNames(t, f.dir); got != ".incoming-stuck 1 numbered" {
		t.Errorf("folder holds %s", got)
	}
	if !strings.Contains(f.logs.String(), "an interrupted upload's leftovers can't be deleted") {
		t.Errorf("logs:\n%s", f.logs.String())
	}
	noLeaks(t, f.logs.String())
}

// A report's folder and its screenshots.
func TestTheStartWithBadReportFolders(t *testing.T) {
	type check func(t *testing.T, f *fixture)
	sendThen := func(state string, folder string) check {
		return func(t *testing.T, f *fixture) {
			fake := orcatest.New(t)
			f.sender(fake, time.Second).sendDue(context.Background())
			if r := f.report(t, 1); r.State != state {
				t.Errorf("report = %s, want %s", r.State, state)
			}
			if got := dirNames(t, f.dir); got != folder {
				t.Errorf("folder holds %q, want %q", got, folder)
			}
		}
	}
	for _, tc := range []struct {
		name  string
		ended bool // the report is sent, not pending
		make  func(t *testing.T, dir string)
		check check
	}{
		{"pending, folder missing", false, func(t *testing.T, d string) { os.RemoveAll(d) },
			sendThen(store.ReportFailed, "numbered")},
		{"pending, folder empty", false, func(t *testing.T, d string) { os.Remove(filepath.Join(d, "1.png")) },
			sendThen(store.ReportFailed, "numbered")},
		{"pending, folder a file", false, func(t *testing.T, d string) { os.RemoveAll(d); os.WriteFile(d, []byte("x"), 0o600) },
			sendThen(store.ReportFailed, "numbered")},
		{"pending, screenshot empty", false, func(t *testing.T, d string) { os.WriteFile(filepath.Join(d, "1.png"), nil, 0o600) },
			sendThen(store.ReportFailed, "numbered")},
		{"pending, screenshot unreadable", false, func(t *testing.T, d string) { unreadable(t, filepath.Join(d, "1.png")) },
			sendThen(store.ReportPending, "1 numbered")},
		{"pending, folder unreadable", false, func(t *testing.T, d string) { unreadable(t, d) },
			sendThen(store.ReportPending, "1 numbered")},
		{"sent, folder unreadable", true, func(t *testing.T, d string) { unreadable(t, d) },
			func(t *testing.T, f *fixture) {
				os.Chmod(filepath.Join(f.dir, "1"), 0o700)
				if got := dirNames(t, f.dir); got != "1 numbered" {
					t.Errorf("folder holds %q", got)
				}
			}},
		{"sent, folder a file", true, func(t *testing.T, d string) { os.RemoveAll(d); os.WriteFile(d, []byte("x"), 0o600) },
			func(t *testing.T, f *fixture) {
				// Not a report folder: the service never made it, and leaves it.
				if got := dirNames(t, f.dir); got != "1 numbered" {
					t.Errorf("folder holds %q", got)
				}
			}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFixture(t)
			f.receive(t, buggerID, shots(t, 1))
			if tc.ended {
				f.st.SettleReport(context.Background(), 1, store.ReportSent, "BUG-1", f.clock.Now())
			}
			tc.make(t, filepath.Join(f.dir, "1"))
			f.restart(t)
			tc.check(t, f)
			noLeaks(t, f.logs.String())
			if n := f.freshNumber(t); n != 2 {
				t.Errorf("a fresh database's first number = %d, want 2", n)
			}
		})
	}
}

// A report that ends with its folder already gone stops counting toward the
// caps at once.
func TestAnEndedReportWithNoFolderLeavesTheCaps(t *testing.T) {
	f := newFixture(t)
	f.in.MaxReports = 1
	f.receive(t, buggerID, shots(t, 1))
	os.RemoveAll(filepath.Join(f.dir, "1"))
	f.sender(orcatest.New(t), time.Second).sendDue(context.Background())
	if r := f.report(t, 1); r.State != store.ReportFailed {
		t.Fatalf("report = %s", r.State)
	}
	if _, err := f.in.Receive(context.Background(), reader(buggerRequest("29DE9A9B-DB9A-4B3A-A716-AA58EB9649B9", "x", nil))); err != nil {
		t.Errorf("the next report: %v", err)
	}
}

// A report from an earlier build that no start could decide is never sent
// as it stands; the next start that can read the folder decides it.
func TestAnUndecidedOldReportWaitsForAStart(t *testing.T) {
	f := newFixture(t)
	f.receive(t, buggerID, nil)
	os.WriteFile(filepath.Join(f.dir, "1", "1.png"), pngBytes(t), 0o600)
	f.exec(t, "UPDATE reports SET attach = '', screenshots = 'png' WHERE number = 1")
	unreadable(t, f.dir)
	f.restart(t)
	fake := orcatest.New(t)
	f.sender(fake, time.Second).sendDue(context.Background())
	if fake.Requests() != 0 || f.report(t, 1).State != store.ReportPending {
		t.Fatalf("an undecided report was sent: %d requests", fake.Requests())
	}
	os.Chmod(f.dir, 0o700)
	f.restart(t)
	f.clock.Add(time.Hour)
	f.sender(fake, time.Second).sendDue(context.Background())
	if tasks := fake.Tasks(); len(tasks) != 1 || len(tasks[0].Attachments) != 1 {
		t.Errorf("tasks = %+v", tasks)
	}
}

// The record only ever rises: a write of a lower number, as Discard makes
// for an older report after a failed write, leaves the higher one, and
// writers at once leave the highest.
func TestTheNumberRecordNeverGoesBack(t *testing.T) {
	f := newFixture(t)
	os.MkdirAll(f.dir, 0o700)
	f.restart(t)
	record := filepath.Join(f.dir, numberedFile)
	if err := f.in.writeNumbered(5); err != nil {
		t.Fatal(err)
	}
	if err := f.in.writeNumbered(3); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(record); string(b) != "5\n" {
		t.Errorf("record = %q after writing 5 then 3, want 5", b)
	}
	done := make(chan error)
	for n := range int64(50) {
		go func() { done <- f.in.writeNumbered(50 - n) }()
	}
	for range 50 {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	if b, _ := os.ReadFile(record); string(b) != "50\n" {
		t.Errorf("record = %q after writers at once, want 50", b)
	}
}
