// Package orca creates tasks through Orca's public task-intake API,
// POST /api/v1/tasks, with a workspace API key. The API is documented in
// ky1ejs/orca's docs/api.md and served by backend/src/api/v1/tasks.ts.
//
// Orca keeps each Idempotency-Key for 30 days: a request repeated with the
// same key and body within that time gets the task the first one created
// (200), never a second task. That is what lets the sender retry after a
// timeout. The key is a secret and is never logged.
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

// Client creates Orca tasks.
type Client struct {
	hc   *http.Client
	base string
	key  string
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
// and tasks.ts at a6efa9d: the route, the key's scopes and the rate limit
// are checked first), so such a request never used its key.
func (e *StatusError) Global() bool {
	switch e.Status {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound, http.StatusTooManyRequests:
		return true
	}
	return false
}

// CreateTask sends task, the JSON of Orca's task part, as a new task with no
// attachments, under idempotencyKey. It returns the task on 201, and on 200
// when an earlier request with this key already created it. Any other answer
// is a *StatusError; an error that isn't one means no answer arrived, and
// Orca may or may not have created the task.
func (c *Client) CreateTask(ctx context.Context, idempotencyKey string, task []byte) (Task, error) {
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	h := textproto.MIMEHeader{}
	h.Set("Content-Disposition", `form-data; name="task"`)
	h.Set("Content-Type", "application/json")
	part, err := mw.CreatePart(h)
	if err != nil {
		return Task{}, err
	}
	part.Write(task)
	if err := mw.Close(); err != nil {
		return Task{}, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+"/api/v1/tasks", bytes.NewReader(body.Bytes()))
	if err != nil {
		return Task{}, err
	}
	req.Header.Set("Authorization", "Bearer "+c.key)
	req.Header.Set("Idempotency-Key", idempotencyKey)
	req.Header.Set("Content-Type", mw.FormDataContentType())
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
