// Package orcatest is a fake of Orca's task-intake API, POST /api/v1/tasks,
// for tests. It checks each request as Orca does, in Orca's order
// (backend/src/api/v1/handler.ts, tasks.ts and task-input.ts in ky1ejs/orca
// at 000a2a1): the Content-Length (411, 413 over 52 MiB), the API key, an
// Idempotency-Key, one task part of JSON with only known fields, and 0 to 5
// images and at most 3 other files. Like Orca, a repeated key gets the task it made (200)
// when the request's fingerprint matches (the task JSON and each attachment's
// declared type, size and bytes, in order) and 422 when it doesn't, before
// anything else is validated. Each attachment must be declared image/png or
// image/jpeg, start with that format's signature, and be 1 byte to 10 MiB,
// or be declared text/plain and be UTF-8 of 1 byte to 2 MiB.
// With NoStorage set, a request with attachments gets 503
// storage_unavailable. Like Orca's Postgres, it can't store a NUL: a
// description holding one gets 500.
package orcatest

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
)

// Key is the made-up API key the fake accepts.
const Key = "orca_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"

// Orca's limits (handler.ts, task-input.ts).
const (
	maxBody        = 52 << 20
	maxAttachments = 5
	maxAttachment  = 10 << 20
	maxTextFile    = 2 << 20
	maxFiles       = 3
)

// Step scripts one request. A Status answers with that error, with Code as
// its error code ("scripted" if empty), instead of handling the request.
// Otherwise the request is handled, and Hang delays the answer, as when Orca
// made the task but its answer was lost. A step is taken when the request's
// headers arrive.
type Step struct {
	Status     int
	Code       string
	RetryAfter string
	Hang       time.Duration
	// ReadDelay holds off reading the request's body, as a slow upload
	// does: the client is still sending when it gives up.
	ReadDelay time.Duration
}

// Attachment is a file the fake stored with a task.
type Attachment struct {
	ContentType string
	Data        []byte
}

// Task is a task the fake created.
type Task struct {
	DisplayID      string
	IdempotencyKey string
	Title          string
	Description    string
	Attachments    []Attachment
	fingerprint    string
}

// Request is one request that reached the handler: its Idempotency-Key and
// the SHA-256 of its raw body.
type Request struct {
	IdempotencyKey string
	BodySHA256     string
}

// Server is the fake.
type Server struct {
	*httptest.Server

	mu        sync.Mutex
	steps     []Step
	failKeys  map[string]int
	noStorage bool
	refusals  bool
	tasks     []Task
	byKey     map[string]int
	requests  []Request
	problems  []string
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

// NoStorage makes the fake an Orca without attachment storage: a request
// with attachments that passes every other check gets 503
// storage_unavailable, before its key is recorded.
func (s *Server) NoStorage(on bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.noStorage = on
}

// ExpectRefusals makes a bad task or attachment an answer the test wants:
// the fake refuses it with 400 as Orca does, without failing the test.
func (s *Server) ExpectRefusals() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.refusals = true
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
	return len(s.requests)
}

// Received returns every request that arrived, in order.
func (s *Server) Received() []Request {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]Request(nil), s.requests...)
}

// Problems lists requests the real API would have refused as malformed.
func (s *Server) Problems() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.problems...)
}

func apiError(status int, code string) (int, string) {
	return status, fmt.Sprintf(`{"error":{"code":%q,"message":"fake"}}`, code)
}

func (s *Server) handle(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	var step Step
	if len(s.steps) > 0 {
		step, s.steps = s.steps[0], s.steps[1:]
	}
	if st, ok := s.failKeys[r.Header.Get("Idempotency-Key")]; ok {
		step = Step{Status: st}
	}
	s.mu.Unlock()
	if step.ReadDelay > 0 {
		select {
		case <-time.After(step.ReadDelay):
		case <-r.Context().Done():
			return
		}
	}
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		return
	}
	sum := sha256.Sum256(raw)
	s.mu.Lock()
	s.requests = append(s.requests, Request{r.Header.Get("Idempotency-Key"), hex.EncodeToString(sum[:])})
	s.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	if step.Status != 0 {
		if step.RetryAfter != "" {
			w.Header().Set("Retry-After", step.RetryAfter)
		}
		_, body := apiError(step.Status, cmpOr(step.Code, "scripted"))
		w.WriteHeader(step.Status)
		io.WriteString(w, body)
		return
	}
	status, body := s.create(r, raw)
	if step.Hang > 0 {
		select {
		case <-time.After(step.Hang):
		case <-r.Context().Done():
			return
		}
	}
	w.WriteHeader(status)
	io.WriteString(w, body)
}

func cmpOr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func (s *Server) problem(format string, args ...any) (int, string) {
	s.mu.Lock()
	s.problems = append(s.problems, fmt.Sprintf(format, args...))
	s.mu.Unlock()
	return apiError(http.StatusBadRequest, "invalid_request")
}

// fingerprint is Orca's requestFingerprint: the task JSON, then each file's
// declared type, size and bytes.
func fingerprint(task []byte, files []Attachment) string {
	h := sha256.New()
	fmt.Fprintf(h, "task:%d:", len(task))
	h.Write(task)
	for _, f := range files {
		fmt.Fprintf(h, "\nfile:%s:%d:", f.ContentType, len(f.Data))
		h.Write(f.Data)
	}
	return hex.EncodeToString(h.Sum(nil))
}

var signatures = map[string][]byte{
	"image/png":  {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'},
	"image/jpeg": {0xff, 0xd8, 0xff},
}

// create checks and handles one request, in Orca's order, returning the
// status and body.
func (s *Server) create(r *http.Request, raw []byte) (int, string) {
	if r.Method != http.MethodPost || r.URL.Path != "/api/v1/tasks" {
		return s.problem("%s %s", r.Method, r.URL.Path)
	}
	length := r.Header.Get("Content-Length")
	if length == "" {
		s.problem("no Content-Length")
		return apiError(http.StatusLengthRequired, "length_required")
	}
	if n, err := strconv.ParseInt(length, 10, 64); err != nil || n > maxBody {
		s.problem("Content-Length %s over 52 MiB", length)
		return apiError(http.StatusRequestEntityTooLarge, "payload_too_large")
	}
	if r.Header.Get("Authorization") != "Bearer "+Key {
		return apiError(http.StatusUnauthorized, "unauthorized")
	}
	key := r.Header.Get("Idempotency-Key")
	if len(key) < 1 || len(key) > 100 || strings.ContainsFunc(key, func(c rune) bool { return c < 0x21 || c > 0x7e }) {
		return s.problem("Idempotency-Key %q", key)
	}
	mt, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mt != "multipart/form-data" {
		return s.problem("Content-Type %q", r.Header.Get("Content-Type"))
	}
	mr := multipart.NewReader(bytes.NewReader(raw), params["boundary"])
	var taskJSON []byte
	var files []Attachment
	for {
		p, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			return s.problem("multipart: %v", err)
		}
		data, _ := io.ReadAll(p)
		switch {
		case p.FormName() == "task" && taskJSON == nil && p.FileName() == "":
			taskJSON = data
		case p.FormName() == "attachment" && p.FileName() != "":
			files = append(files, Attachment{ContentType: p.Header.Get("Content-Type"), Data: data})
		default:
			return s.problem("part %q", p.FormName())
		}
	}
	if taskJSON == nil {
		return s.problem("no task part")
	}
	texts := 0
	for _, f := range files {
		if f.ContentType == "text/plain" {
			texts++
		}
	}
	if len(files)-texts > maxAttachments || texts > maxFiles {
		return s.problem("%d attachments", len(files))
	}

	fp := fingerprint(taskJSON, files)
	s.mu.Lock()
	defer s.mu.Unlock()
	if i, ok := s.byKey[key]; ok {
		if s.tasks[i].fingerprint != fp {
			return apiError(http.StatusUnprocessableEntity, "idempotency_key_reused")
		}
		return http.StatusOK, fmt.Sprintf(`{"id":"task-%d","displayId":%q}`, i+1, s.tasks[i].DisplayID)
	}
	var in struct {
		Title       string `json:"title"`
		Description string `json:"description"`
	}
	dec := json.NewDecoder(bytes.NewReader(taskJSON))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&in); err != nil || strings.TrimSpace(in.Title) == "" || len(in.Title) > 200 ||
		len(in.Description) > 50000 {
		s.problems = append(s.problems, fmt.Sprintf("task JSON %s", taskJSON))
		return apiError(http.StatusBadRequest, "invalid_request")
	}
	for i, f := range files {
		sig, known := signatures[f.ContentType]
		limit := maxAttachment
		if f.ContentType == "text/plain" {
			known, limit = utf8.Valid(f.Data), maxTextFile
		}
		if !known || len(f.Data) == 0 || len(f.Data) > limit || !bytes.HasPrefix(f.Data, sig) {
			if !s.refusals {
				s.problems = append(s.problems, fmt.Sprintf("attachment %d: %s, %d bytes", i+1, f.ContentType, len(f.Data)))
			}
			return apiError(http.StatusBadRequest, "invalid_request")
		}
	}
	if len(files) > 0 && s.noStorage {
		return apiError(http.StatusServiceUnavailable, "storage_unavailable")
	}
	if strings.ContainsRune(in.Title+in.Description, 0) {
		return apiError(http.StatusInternalServerError, "internal")
	}
	t := Task{DisplayID: fmt.Sprintf("BUG-%d", len(s.tasks)+1), IdempotencyKey: key, Title: in.Title,
		Description: in.Description, Attachments: files, fingerprint: fp}
	s.byKey[key] = len(s.tasks)
	s.tasks = append(s.tasks, t)
	return http.StatusCreated, fmt.Sprintf(`{"id":"task-%d","displayId":%q}`, len(s.tasks), t.DisplayID)
}
