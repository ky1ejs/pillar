package orca_test

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/orca"
	"github.com/ky1ejs/pillar/service/internal/orca/orcatest"
)

func TestCreateTaskAndReplay(t *testing.T) {
	f := orcatest.New(t)
	c := orca.New(f.Client(), f.URL, orcatest.Key)
	body := []byte(`{"title":"Bugger report 1","description":"made up"}`)

	got, err := c.CreateTask(context.Background(), "pillar-report-1-x", orca.Request{Task: body})
	if err != nil || got.DisplayID != "BUG-1" {
		t.Fatalf("CreateTask = %+v, %v", got, err)
	}
	// The same key and body again gets the same task, not a second one.
	again, err := c.CreateTask(context.Background(), "pillar-report-1-x", orca.Request{Task: body})
	if err != nil || again != got {
		t.Fatalf("replay = %+v, %v; want %+v", again, err, got)
	}
	if n := len(f.Tasks()); n != 1 {
		t.Errorf("fake holds %d tasks, want 1", n)
	}
	// Another body under the key is refused for good.
	_, err = c.CreateTask(context.Background(), "pillar-report-1-x", orca.Request{Task: []byte(`{"title":"other"}`)})
	var se *orca.StatusError
	if !errors.As(err, &se) || se.Status != http.StatusUnprocessableEntity || se.Retryable() {
		t.Errorf("reused key = %v, want a 422 that isn't retryable", err)
	}
}

func TestStatusErrors(t *testing.T) {
	f := orcatest.New(t)
	for _, tc := range []struct {
		step      orcatest.Step
		retryable bool
		after     time.Duration
	}{
		{orcatest.Step{Status: 503}, true, 0},
		{orcatest.Step{Status: 429, RetryAfter: "7"}, true, 7 * time.Second},
		{orcatest.Step{Status: 409}, true, 0},
		{orcatest.Step{Status: 401}, true, 0},
		{orcatest.Step{Status: 400}, false, 0},
		{orcatest.Step{Status: 410}, false, 0},
		{orcatest.Step{Status: 413}, false, 0},
	} {
		f.Script(tc.step)
		_, err := orca.New(f.Client(), f.URL, orcatest.Key).CreateTask(context.Background(), "k", orca.Request{Task: []byte(`{"title":"t"}`)})
		var se *orca.StatusError
		if !errors.As(err, &se) || se.Status != tc.step.Status || se.Retryable() != tc.retryable ||
			se.RetryAfter != tc.after || se.Code != "scripted" {
			t.Errorf("status %d: err = %#v", tc.step.Status, err)
		}
	}
}

func TestWrongKeyIsRetryable(t *testing.T) {
	f := orcatest.New(t)
	_, err := orca.New(f.Client(), f.URL, "orca_wrong").CreateTask(context.Background(), "k", orca.Request{Task: []byte(`{"title":"t"}`)})
	var se *orca.StatusError
	if !errors.As(err, &se) || se.Status != 401 || !se.Retryable() {
		t.Errorf("err = %v, want a retryable 401", err)
	}
}

// Fixture images, made here: the signatures Orca checks, then filler.
var (
	pngData  = append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, "made-up png"...)
	jpegData = append([]byte{0xff, 0xd8, 0xff, 0xe0}, "made-up jpeg"...)
)

func withShots() orca.Request {
	return orca.Request{
		Task:     []byte(`{"title":"Bugger report 2","description":"made up"}`),
		Boundary: "pillar-0123456789abcdef0123456789abcdef",
		Attachments: []orca.Attachment{
			{Name: "1.png", ContentType: "image/png", Data: pngData},
			{Name: "2.jpg", ContentType: "image/jpeg", Data: jpegData},
		},
	}
}

// The attachments go in the request that creates the task, in order, and a
// retry sends the same bytes: one task, one set of files.
func TestCreateTaskWithAttachments(t *testing.T) {
	f := orcatest.New(t)
	c := orca.New(f.Client(), f.URL, orcatest.Key)
	for range 2 {
		if got, err := c.CreateTask(context.Background(), "pillar-report-2-x", withShots()); err != nil || got.DisplayID != "BUG-1" {
			t.Fatalf("CreateTask = %+v, %v", got, err)
		}
	}
	tasks := f.Tasks()
	if len(tasks) != 1 || len(tasks[0].Attachments) != 2 || tasks[0].Attachments[1].ContentType != "image/jpeg" ||
		!bytes.Equal(tasks[0].Attachments[0].Data, pngData) {
		t.Fatalf("tasks = %+v", tasks)
	}
	if got := f.Received(); len(got) != 2 || got[0].BodySHA256 != got[1].BodySHA256 {
		t.Errorf("the retry's body differs from the first: %+v", got)
	}

	// Orca's fingerprint covers the files: the same task JSON with a file
	// left out, changed or reordered is another request, refused with 422.
	for _, change := range []func(*orca.Request){
		func(r *orca.Request) { r.Attachments = r.Attachments[:1] },
		func(r *orca.Request) { r.Attachments[1].Data = append([]byte{0xff, 0xd8, 0xff, 0xe1}, "other"...) },
		func(r *orca.Request) { r.Attachments[0], r.Attachments[1] = r.Attachments[1], r.Attachments[0] },
	} {
		r := withShots()
		change(&r)
		_, err := c.CreateTask(context.Background(), "pillar-report-2-x", r)
		var se *orca.StatusError
		if !errors.As(err, &se) || se.Status != http.StatusUnprocessableEntity || se.Code != "idempotency_key_reused" {
			t.Errorf("changed attachments = %v, want 422", err)
		}
	}
}

func TestBodyIsTheSameEveryTimeAndSizeMatches(t *testing.T) {
	r := withShots()
	a, ctype, err := r.Body()
	if err != nil {
		t.Fatal(err)
	}
	b, _, _ := r.Body()
	if !bytes.Equal(a, b) || ctype != "multipart/form-data; boundary="+r.Boundary {
		t.Errorf("bodies differ, or content type %q", ctype)
	}
	if r.Size() != int64(len(a)) {
		t.Errorf("Size = %d, body is %d bytes", r.Size(), len(a))
	}
	if want := `Content-Disposition: form-data; name="attachment"; filename="2.jpg"` + "\r\nContent-Type: image/jpeg\r\n\r\n"; !bytes.Contains(a, []byte(want)) {
		t.Errorf("body lacks %q:\n%q", want, a)
	}
	none := orca.Request{Task: r.Task}
	body, _, _ := none.Body()
	if none.Size() != int64(len(body)) {
		t.Errorf("Size without a boundary = %d, body is %d bytes", none.Size(), len(body))
	}
}

// An Orca with no attachment storage answers 503 storage_unavailable before
// it records the key; that 503 is retried, and leaves the key unused.
func TestStorageUnavailable(t *testing.T) {
	f := orcatest.New(t)
	f.NoStorage(true)
	c := orca.New(f.Client(), f.URL, orcatest.Key)
	_, err := c.CreateTask(context.Background(), "pillar-report-2-x", withShots())
	var se *orca.StatusError
	if !errors.As(err, &se) || se.Status != 503 || se.Code != orca.StorageUnavailable || !se.Retryable() ||
		se.Global() || !se.KeyUnused() {
		t.Fatalf("err = %#v", err)
	}
	f.NoStorage(false)
	if got, err := c.CreateTask(context.Background(), "pillar-report-2-x", withShots()); err != nil || got.DisplayID != "BUG-1" {
		t.Errorf("once storage is there: %+v, %v", got, err)
	}
	for _, tc := range []struct {
		e    orca.StatusError
		want bool
	}{
		{orca.StatusError{Status: 503}, false},
		{orca.StatusError{Status: 500, Code: orca.StorageUnavailable}, false},
		{orca.StatusError{Status: 401}, true},
		{orca.StatusError{Status: 429}, true},
		{orca.StatusError{Status: 409}, false},
	} {
		if got := tc.e.KeyUnused(); got != tc.want {
			t.Errorf("%d %s: KeyUnused = %v", tc.e.Status, tc.e.Code, got)
		}
	}
}

// A request's deadline scales with its body: 30 seconds to answer plus the
// body at 256 KiB a second, so the largest body Orca takes gets about 4
// minutes, not the egress client's 30 seconds.
func TestUploadDeadline(t *testing.T) {
	if got := orca.UploadDeadline(0); got != 30*time.Second {
		t.Errorf("empty body: %v", got)
	}
	if got := orca.UploadDeadline(orca.MaxBody); got != 238*time.Second {
		t.Errorf("52 MiB: %v", got)
	}

	// An upload Orca reads too slowly for the deadline times out, and makes
	// no task; one it reads in time goes.
	f := orcatest.New(t)
	c := orca.New(f.Client(), f.URL, orcatest.Key)
	var sizes []int64
	c.Deadline = func(size int64) time.Duration { sizes = append(sizes, size); return 100 * time.Millisecond }
	f.Script(orcatest.Step{ReadDelay: 2 * time.Second})
	_, err := c.CreateTask(context.Background(), "pillar-report-2-x", withShots())
	var ne interface{ Timeout() bool }
	if !errors.As(err, &ne) || !ne.Timeout() || len(f.Tasks()) != 0 {
		t.Fatalf("slow upload: err = %v, %d tasks", err, len(f.Tasks()))
	}
	body, _, _ := withShots().Body()
	if len(sizes) != 1 || sizes[0] != int64(len(body)) {
		t.Errorf("deadline asked for %v, want the body's %d bytes", sizes, len(body))
	}
	c.Deadline = nil
	f.Script(orcatest.Step{ReadDelay: 100 * time.Millisecond})
	if got, err := c.CreateTask(context.Background(), "pillar-report-2-x", withShots()); err != nil || got.DisplayID != "BUG-1" {
		t.Errorf("in time: %+v, %v", got, err)
	}
}
