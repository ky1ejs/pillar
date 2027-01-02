// Package orca creates tasks through Orca's public task-intake API,
// POST /api/v1/tasks, with a workspace API key. The API is documented in
// ky1ejs/orca's docs/api.md and served by backend/src/api/v1/handler.ts,
// tasks.ts and task-input.ts (read at commit 000a2a1).
//
// Orca keeps each Idempotency-Key for 30 days: a request repeated with the
// same key and body within that time gets the task the first one created
// (200), never a second task. "The same body" is Orca's fingerprint of it:
// the SHA-256 of the task part's JSON and of each attachment's declared type,
// size and bytes, in order (requestFingerprint in task-input.ts). Another
// body under a used key gets 422. That is what lets the sender retry after a
// timeout. The API key is a secret and is never logged.
package orca

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"strconv"
	"time"
)

// BaseURL is Orca's API. Its host is on the egress allow list.
const BaseURL = "https://orca-api.fly.dev"

// maxResponse bounds how much of an answer is read.
const maxResponse = 64 << 10

// What Orca takes in one request (handler.ts and task-input.ts at 000a2a1;
// attachment-types.json at 4f606b6 for the text and total limits).
const (
	// MaxBody is the largest request, by its Content-Length.
	MaxBody = 52 << 20
	// MaxAttachments is the most images.
	MaxAttachments = 5
	// MaxAttachmentBytes is the largest attachment; the smallest is 1 byte.
	MaxAttachmentBytes = 10 << 20
	// MaxTextBytes is the largest text file.
	MaxTextBytes = 2 << 20
	// MaxFileBytes is the most all attachments may add up to.
	MaxFileBytes = 50 << 20
)

// Attachment is one file sent with a task: a PNG, a JPEG or plain text. Orca
// takes its type from Name's extension, checks the content against it, and
// names the file itself, so Name never reaches a person.
type Attachment struct {
	Name        string
	ContentType string // image/png, image/jpeg or text/plain
	Data        []byte
}

// Request is one task to create: the JSON of its task part, its attachments
// in order, and the multipart boundary. Body builds the same bytes from the
// same Request every time.
type Request struct {
	Task        []byte
	Attachments []Attachment
	Boundary    string
}

// Body returns the request's multipart body and its Content-Type: the task
// part, then one attachment part per file, in order.
func (r Request) Body() ([]byte, string, error) {
	var body bytes.Buffer
	body.Grow(int(r.Size()))
	ctype, err := r.write(&body)
	return body.Bytes(), ctype, err
}

// Size returns the length of Body's bytes without building them: the parts'
// framing doesn't depend on their contents.
func (r Request) Size() int64 {
	frame := Request{Boundary: r.Boundary, Attachments: make([]Attachment, len(r.Attachments))}
	n := int64(len(r.Task))
	for i, a := range r.Attachments {
		frame.Attachments[i] = Attachment{Name: a.Name, ContentType: a.ContentType}
		n += int64(len(a.Data))
	}
	var count countWriter
	frame.write(&count)
	return n + int64(count)
}

type countWriter int64

func (c *countWriter) Write(p []byte) (int, error) { *c += countWriter(len(p)); return len(p), nil }

func (r Request) write(w io.Writer) (string, error) {
	mw := multipart.NewWriter(w)
	if r.Boundary != "" {
		if err := mw.SetBoundary(r.Boundary); err != nil {
			return "", err
		}
	}
	h := textproto.MIMEHeader{}
	h.Set("Content-Disposition", `form-data; name="task"`)
	h.Set("Content-Type", "application/json")
	part, err := mw.CreatePart(h)
	if err != nil {
		return "", err
	}
	part.Write(r.Task)
	for _, a := range r.Attachments {
		h := textproto.MIMEHeader{}
		h.Set("Content-Disposition", fmt.Sprintf(`form-data; name="attachment"; filename=%q`, a.Name))
		h.Set("Content-Type", a.ContentType)
		part, err := mw.CreatePart(h)
		if err != nil {
			return "", err
		}
		part.Write(a.Data)
	}
	return mw.FormDataContentType(), mw.Close()
}

// Client creates Orca tasks.
type Client struct {
	hc   *http.Client
	base string
	key  string
	// Deadline gives a request with a body of size bytes its deadline,
	// UploadDeadline if nil. The client hc's own timeout still applies, so
	// give it one at least UploadDeadline(MaxBody).
	Deadline func(size int64) time.Duration
}

// The upload a deadline allows for: 30 seconds for Orca to answer, plus the
// body at 256 KiB a second (2 Mbit/s), a slow home uplink. A 52 MiB body
// gets 238 seconds.
const (
	answerTime    = 30 * time.Second
	minUploadRate = 256 << 10 // bytes a second
)

// UploadDeadline is how long a request with a body of size bytes may take,
// upload and answer.
func UploadDeadline(size int64) time.Duration {
	return answerTime + time.Duration(size)*time.Second/minUploadRate
}

// New returns a client that sends through hc, which is egress.NewClient() in
// production, to base (BaseURL outside tests), with the API key key.
func New(hc *http.Client, base, key string) *Client {
	return &Client{hc: hc, base: base, key: key}
}

// Task is the task Orca created.
type Task struct {
	ID        string `json:"id"`
	DisplayID string `json:"displayId"`
}

// StatusError is an answer from Orca other than 200 or 201.
type StatusError struct {
	Status int
	// Code is Orca's error code, such as idempotency_conflict, if it sent one.
	Code string
	// RetryAfter is the Retry-After header of a 429, or zero.
	RetryAfter time.Duration
}

func (e *StatusError) Error() string {
	return fmt.Sprintf("orca answered %d %s", e.Status, e.Code)
}

// Retryable reports whether the same request may succeed later: the key or
// Orca's configuration may be fixed (401, 403, 404), the first request is
// still running (409), a rate limit (429), or Orca's own failure (5xx).
// Everything else is a refusal of this request that a retry would repeat.
func (e *StatusError) Retryable() bool {
	switch e.Status {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound, http.StatusRequestTimeout,
		http.StatusConflict, http.StatusTooManyRequests:
		return true
	}
	return e.Status >= 500
}

// Global reports whether the failure is about the service's access to Orca
// rather than this request: the key (401, 403), the address (404) or a rate
// limit (429). Every other request would meet it too. Orca gives each of
// these before it reads the Idempotency-Key (backend/src/api/v1/handler.ts
// and tasks.ts at 000a2a1: the route, the key's scopes and the rate limit
// are checked first), so such a request never used its key. (Orca's other
// 403, for a label or project outside the key's workspace, comes later; the
// service sends neither.)
func (e *StatusError) Global() bool {
	switch e.Status {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound, http.StatusTooManyRequests:
		return true
	}
	return false
}

// StorageUnavailable is Orca's error code, with a 503, for a request with
// attachments when it has no attachment storage. Orca gives it after its
// replay check and before it reserves the Idempotency-Key (tasks.ts at
// 000a2a1), so such a request never recorded the key.
const StorageUnavailable = "storage_unavailable"

// KeyUnused reports whether Orca answered before it could record the
// Idempotency-Key: the Global refusals, and a 503 storage_unavailable.
func (e *StatusError) KeyUnused() bool {
	return e.Global() || (e.Status == http.StatusServiceUnavailable && e.Code == StorageUnavailable)
}

// CreateTask sends r as a new task under idempotencyKey. It returns the task
// on 201, and on 200 when an earlier request with this key and body already
// created it. Any other answer is a *StatusError; an error that isn't one
// means no answer arrived, and Orca may or may not have created the task.
// Orca stores a task and its attachments together or not at all.
func (c *Client) CreateTask(ctx context.Context, idempotencyKey string, r Request) (Task, error) {
	body, ctype, err := r.Body()
	if err != nil {
		return Task{}, err
	}
	deadline := c.Deadline
	if deadline == nil {
		deadline = UploadDeadline
	}
	ctx, cancel := context.WithTimeout(ctx, deadline(int64(len(body))))
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+"/api/v1/tasks", bytes.NewReader(body))
	if err != nil {
		return Task{}, err
	}
	req.Header.Set("Authorization", "Bearer "+c.key)
	req.Header.Set("Idempotency-Key", idempotencyKey)
	req.Header.Set("Content-Type", ctype)
	resp, err := c.hc.Do(req)
	if err != nil {
		return Task{}, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxResponse))
	if err != nil {
		return Task{}, err
	}
	if resp.StatusCode == http.StatusOK || resp.StatusCode == http.StatusCreated {
		var t Task
		if err := json.Unmarshal(data, &t); err != nil || t.DisplayID == "" {
			return Task{}, fmt.Errorf("orca answered %d without a task", resp.StatusCode)
		}
		return t, nil
	}
	se := &StatusError{Status: resp.StatusCode}
	var e struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if json.Unmarshal(data, &e) == nil && len(e.Error.Code) <= 64 {
		se.Code = e.Error.Code
	}
	if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && s > 0 {
		se.RetryAfter = time.Duration(s) * time.Second
	}
	return Task{}, se
}
