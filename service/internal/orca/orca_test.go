package orca_test

import (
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

	got, err := c.CreateTask(context.Background(), "pillar-report-1-x", body)
	if err != nil || got.DisplayID != "BUG-1" {
		t.Fatalf("CreateTask = %+v, %v", got, err)
	}
	// The same key and body again gets the same task, not a second one.
	again, err := c.CreateTask(context.Background(), "pillar-report-1-x", body)
	if err != nil || again != got {
		t.Fatalf("replay = %+v, %v; want %+v", again, err, got)
	}
	if n := len(f.Tasks()); n != 1 {
		t.Errorf("fake holds %d tasks, want 1", n)
	}
	// Another body under the key is refused for good.
	_, err = c.CreateTask(context.Background(), "pillar-report-1-x", []byte(`{"title":"other"}`))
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
		_, err := orca.New(f.Client(), f.URL, orcatest.Key).CreateTask(context.Background(), "k", []byte(`{"title":"t"}`))
		var se *orca.StatusError
		if !errors.As(err, &se) || se.Status != tc.step.Status || se.Retryable() != tc.retryable ||
			se.RetryAfter != tc.after || se.Code != "scripted" {
			t.Errorf("status %d: err = %#v", tc.step.Status, err)
		}
	}
}

func TestWrongKeyIsRetryable(t *testing.T) {
	f := orcatest.New(t)
	_, err := orca.New(f.Client(), f.URL, "orca_wrong").CreateTask(context.Background(), "k", []byte(`{"title":"t"}`))
	var se *orca.StatusError
	if !errors.As(err, &se) || se.Status != 401 || !se.Retryable() {
		t.Errorf("err = %v, want a retryable 401", err)
	}
}
