// Package orcatest is a fake of Orca's task-intake API, POST /api/v1/tasks,
// for tests. It checks each request as Orca does (docs/api.md in
// ky1ejs/orca): the API key, an Idempotency-Key, one task part of JSON with
// only known fields, and no attachments. Like Orca, a repeated key with the
// same body gets the task it made (200), and with another body 422. Like
// Orca's Postgres, it can't store a NUL: a description holding one gets 500.
package orcatest

import (
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// Key is the made-up API key the fake accepts.
const Key = "orca_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"

// Step scripts one request. A Status answers with that error instead of
// handling the request. Otherwise the request is handled, and Hang delays
// the answer, as when Orca made the task but its answer was lost.
type Step struct {
	Status     int
	RetryAfter string
	Hang       time.Duration
}

// Task is a task the fake created.
type Task struct {
	DisplayID      string
	IdempotencyKey string
	Title          string
	Description    string
	body           string
}

// Server is the fake.
type Server struct {
	*httptest.Server

	mu       sync.Mutex
	steps    []Step
	failKeys map[string]int
	tasks    []Task
	byKey    map[string]int
	requests int
	problems []string
}

// New starts a fake that the test closes when it ends.
func New(t testing.TB) *Server {
	s := &Server{byKey: map[string]int{}, failKeys: map[string]int{}}
	s.Server = httptest.NewServer(http.HandlerFunc(s.handle))
	t.Cleanup(func() {
		s.Close()
		for _, p := range s.Problems() {
			t.Errorf("fake Orca: %s", p)
		}
	})
	return s
}

// Script queues steps for the next requests, one each.
func (s *Server) Script(steps ...Step) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.steps = append(s.steps, steps...)
}

// FailKey answers every request with this Idempotency-Key with status.
func (s *Server) FailKey(key string, status int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.failKeys[key] = status
}

// Tasks returns the tasks created so far.
func (s *Server) Tasks() []Task {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]Task(nil), s.tasks...)
}

// Requests returns how many requests arrived.
func (s *Server) Requests() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.requests
}

// Problems lists requests the real API would have refused as malformed.
func (s *Server) Problems() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.problems...)
}

func apiError(w http.ResponseWriter, status int, code string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	fmt.Fprintf(w, `{"error":{"code":%q,"message":"fake"}}`, code)
}

func (s *Server) handle(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	s.requests++
	var step Step
	if len(s.steps) > 0 {
		step, s.steps = s.steps[0], s.steps[1:]
	}
	if st, ok := s.failKeys[r.Header.Get("Idempotency-Key")]; ok {
		step = Step{Status: st}
	}
	s.mu.Unlock()
	if step.Status != 0 {
		if step.RetryAfter != "" {
			w.Header().Set("Retry-After", step.RetryAfter)
		}
		apiError(w, step.Status, "scripted")
		return
	}
	status, body := s.create(r)
	if step.Hang > 0 {
		select {
		case <-time.After(step.Hang):
		case <-r.Context().Done():
			return
		}
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	io.WriteString(w, body)
}

func (s *Server) problem(format string, args ...any) (int, string) {
	s.mu.Lock()
	s.problems = append(s.problems, fmt.Sprintf(format, args...))
	s.mu.Unlock()
	return http.StatusBadRequest, `{"error":{"code":"invalid_request","message":"fake"}}`
}

// create checks and handles one request, returning the status and body.
func (s *Server) create(r *http.Request) (int, string) {
	if r.Method != http.MethodPost || r.URL.Path != "/api/v1/tasks" {
		return s.problem("%s %s", r.Method, r.URL.Path)
	}
	if r.Header.Get("Authorization") != "Bearer "+Key {
		return http.StatusUnauthorized, `{"error":{"code":"unauthorized","message":"fake"}}`
	}
	key := r.Header.Get("Idempotency-Key")
	if len(key) < 1 || len(key) > 100 || strings.ContainsFunc(key, func(c rune) bool { return c < 0x21 || c > 0x7e }) {
		return s.problem("Idempotency-Key %q", key)
	}
	if r.ContentLength <= 0 {
		return s.problem("no Content-Length")
	}
	mt, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mt != "multipart/form-data" {
		return s.problem("Content-Type %q", r.Header.Get("Content-Type"))
	}
	mr := multipart.NewReader(r.Body, params["boundary"])
	var taskJSON []byte
	for {
		p, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			return s.problem("multipart: %v", err)
		}
		if p.FormName() != "task" || taskJSON != nil {
			return s.problem("part %q", p.FormName())
		}
		taskJSON, _ = io.ReadAll(p)
	}
	if taskJSON == nil {
		return s.problem("no task part")
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if i, ok := s.byKey[key]; ok {
		if s.tasks[i].body != string(taskJSON) {
			return http.StatusUnprocessableEntity, `{"error":{"code":"idempotency_key_reused","message":"fake"}}`
		}
		return http.StatusOK, fmt.Sprintf(`{"id":"task-%d","displayId":%q}`, i+1, s.tasks[i].DisplayID)
	}
	var in struct {
		Title       string `json:"title"`
		Description string `json:"description"`
	}
	dec := json.NewDecoder(strings.NewReader(string(taskJSON)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&in); err != nil || strings.TrimSpace(in.Title) == "" || len(in.Title) > 200 ||
		len(in.Description) > 50000 {
		s.problems = append(s.problems, fmt.Sprintf("task JSON %s", taskJSON))
		return http.StatusBadRequest, `{"error":{"code":"invalid_request","message":"fake"}}`
	}
	if strings.ContainsRune(in.Title+in.Description, 0) {
		return http.StatusInternalServerError, `{"error":{"code":"internal","message":"fake"}}`
	}
	t := Task{DisplayID: fmt.Sprintf("BUG-%d", len(s.tasks)+1), IdempotencyKey: key, Title: in.Title,
		Description: in.Description, body: string(taskJSON)}
	s.byKey[key] = len(s.tasks)
	s.tasks = append(s.tasks, t)
	return http.StatusCreated, fmt.Sprintf(`{"id":"task-%d","displayId":%q}`, len(s.tasks), t.DisplayID)
}
