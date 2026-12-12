// Package gmail is the service's Gmail API client. It covers only the calls
// the service needs, all within the gmail.modify scope: the profile's history
// id, history.list, message metadata (headers and label ids, never a body),
// a search that returns message ids, a thread's message ids and label ids,
// label changes on messages and threads, and listing and creating labels.
//
// Errors carry the method, the path without its query and Gmail's status, and
// never a header value or other mail content.
package gmail

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"

	"github.com/ky1ejs/pillar/service/internal/token"
)

// BaseURL is the Gmail API for the signed-in user.
const BaseURL = "https://gmail.googleapis.com/gmail/v1/users/me"

// Client calls Gmail. Build it with the client egress.NewClient returns.
type Client struct {
	base   string
	http   *http.Client
	tokens token.Source
}

// New returns a client that sends requests to base (BaseURL in production, a
// fake in tests) through hc, authorised by tokens.
func New(hc *http.Client, base string, tokens token.Source) *Client {
	return &Client{base: strings.TrimRight(base, "/"), http: hc, tokens: tokens}
}

// APIError is a non-2xx answer from Gmail.
type APIError struct {
	Method, Path string // the path never includes the query
	Status       int
	// Reason is Google's machine-readable cause, such as rateLimitExceeded.
	Reason string
}

func (e *APIError) Error() string {
	return fmt.Sprintf("gmail %s %s: %d %s", e.Method, e.Path, e.Status, e.Reason)
}

// IsNotFound reports whether err is Gmail answering 404.
func IsNotFound(err error) bool {
	var api *APIError
	return errors.As(err, &api) && api.Status == http.StatusNotFound
}

// Retryable reports whether err is worth retrying after a pause: a failed
// connection, a failure to get an access token that is not a sign-out, a 401, a 429 or 5xx, or a 403 that Gmail says is a rate limit.
func Retryable(err error) bool {
	if err == nil || errors.Is(err, context.Canceled) || errors.Is(err, token.ErrSignedOut) {
		return false
	}
	var api *APIError
	if !errors.As(err, &api) {
		var te *transportError
		var ke *tokenError
		return errors.As(err, &te) || errors.As(err, &ke)
	}
	switch {
	case api.Status == http.StatusUnauthorized:
		// Gmail refused a token the client has already replaced once. The
		// next call refreshes again; if the grant is gone, Google's token
		// endpoint says so with invalid_grant.
		return true
	case api.Status == http.StatusTooManyRequests, api.Status >= 500:
		return true
	case api.Status == http.StatusForbidden:
		return api.Reason == "rateLimitExceeded" || api.Reason == "userRateLimitExceeded"
	}
	return false
}

// transportError is a request that got no answer, with the URL taken out: a
// *url.Error prints the whole URL, query included.
type transportError struct {
	Method, Path string
	Err          error
}

func (e *transportError) Error() string {
	return "gmail " + e.Method + " " + e.Path + ": " + e.Err.Error()
}
func (e *transportError) Unwrap() error { return e.Err }

// Gmail ids are short and alphanumeric. Anything else is refused rather than
// escaped, so an id can't steer a request to another path.
var idRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// ValidID reports whether id looks like a Gmail id, which every method
// taking one requires.
func ValidID(id string) bool { return idRe.MatchString(id) }

func checkID(id string) error {
	if !idRe.MatchString(id) {
		return fmt.Errorf("gmail: %q is not a Gmail id", id)
	}
	return nil
}

// tokenError is a failure to get an access token that is not a sign-out: the
// token endpoint is down or unreachable, or refused the client. It is
// Retryable, so callers back off instead of logging on every poll.
type tokenError struct{ err error }

func (e *tokenError) Error() string { return e.err.Error() }
func (e *tokenError) Unwrap() error { return e.err }

// call sends one request. On a 401 it asks the token source, if it can be
// asked, to drop the token and sends the request once more with a fresh one;
// a second 401 is returned as it is, and Retryable, so callers back off. It
// never resends more than once, and never touches the stored grant: only
// Google's token endpoint answering invalid_grant signs the service out.
func (c *Client) call(ctx context.Context, method, path string, query url.Values, body, out any) error {
	err := c.send(ctx, method, path, query, body, out)
	if !isUnauthorized(err) {
		return err
	}
	inv, ok := c.tokens.(token.Invalidator)
	if !ok {
		return err
	}
	inv.Invalidate()
	return c.send(ctx, method, path, query, body, out)
}

func isUnauthorized(err error) bool {
	var api *APIError
	return errors.As(err, &api) && api.Status == http.StatusUnauthorized
}

func (c *Client) send(ctx context.Context, method, path string, query url.Values, body, out any) error {
	tok, err := c.tokens.AccessToken(ctx)
	if err != nil {
		if errors.Is(err, token.ErrSignedOut) || errors.Is(err, context.Canceled) {
			return err
		}
		return &tokenError{err}
	}
	var rd io.Reader = http.NoBody
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	u := c.base + path
	if len(query) > 0 {
		u += "?" + query.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, method, u, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return &transportError{Method: method, Path: path, Err: err}
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		var e struct {
			Error struct {
				Status string `json:"status"`
				Errors []struct {
					Reason string `json:"reason"`
				} `json:"errors"`
			} `json:"error"`
		}
		_ = json.NewDecoder(io.LimitReader(resp.Body, 1<<16)).Decode(&e)
		reason := e.Error.Status
		if len(e.Error.Errors) > 0 && e.Error.Errors[0].Reason != "" {
			reason = e.Error.Errors[0].Reason
		}
		return &APIError{Method: method, Path: path, Status: resp.StatusCode, Reason: reason}
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

// Profile returns the mailbox's current history id.
func (c *Client) Profile(ctx context.Context) (historyID string, err error) {
	var p struct {
		HistoryID string `json:"historyId"`
	}
	if err := c.call(ctx, http.MethodGet, "/profile", nil, nil, &p); err != nil {
		return "", err
	}
	return p.HistoryID, nil
}

// MessageRef is a message as history.list names it.
type MessageRef struct {
	ID       string   `json:"id"`
	ThreadID string   `json:"threadId"`
	LabelIDs []string `json:"labelIds"`
}

// HistoryRecord is one change to the mailbox. Only the change types asked
// for are filled in.
type HistoryRecord struct {
	ID            string `json:"id"`
	MessagesAdded []struct {
		Message MessageRef `json:"message"`
	} `json:"messagesAdded"`
	LabelsAdded []struct {
		Message  MessageRef `json:"message"`
		LabelIDs []string   `json:"labelIds"`
	} `json:"labelsAdded"`
	LabelsRemoved []struct {
		Message  MessageRef `json:"message"`
		LabelIDs []string   `json:"labelIds"`
	} `json:"labelsRemoved"`
}

// HistoryPage is one page of history.list.
type HistoryPage struct {
	History []HistoryRecord `json:"history"`
	// HistoryID is the mailbox's current history id.
	HistoryID     string `json:"historyId"`
	NextPageToken string `json:"nextPageToken"`
}

// History lists the changes after startID, one page at a time: pass "" as
// pageToken for the first page, then each page's NextPageToken. types limits
// the change types, such as "messageAdded"; none means all. A start id too
// old for Gmail to hold gives an error for which IsNotFound is true.
func (c *Client) History(ctx context.Context, startID, pageToken string, types ...string) (*HistoryPage, error) {
	q := url.Values{"startHistoryId": {startID}, "historyTypes": types}
	if pageToken != "" {
		q.Set("pageToken", pageToken)
	}
	var p HistoryPage
	if err := c.call(ctx, http.MethodGet, "/history", q, nil, &p); err != nil {
		return nil, err
	}
	return &p, nil
}

// Header is one message header.
type Header struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// Message is a message's metadata: its ids, labels and the headers asked
// for. It never holds a body or snippet.
type Message struct {
	ID       string
	ThreadID string
	LabelIDs []string
	Headers  []Header
}

// Header returns the first value of the named header, or "".
func (m Message) Header(name string) string {
	for _, h := range m.Headers {
		if strings.EqualFold(h.Name, name) {
			return h.Value
		}
	}
	return ""
}

// HasLabel reports whether the message carries the label id.
func (m Message) HasLabel(id string) bool {
	for _, l := range m.LabelIDs {
		if l == id {
			return true
		}
	}
	return false
}

// Metadata reads a message with format=metadata, returning only the named
// headers. Gmail sends no body in this format.
func (c *Client) Metadata(ctx context.Context, id string, headers ...string) (Message, error) {
	if err := checkID(id); err != nil {
		return Message{}, err
	}
	var m struct {
		ID       string   `json:"id"`
		ThreadID string   `json:"threadId"`
		LabelIDs []string `json:"labelIds"`
		Payload  struct {
			Headers []Header `json:"headers"`
		} `json:"payload"`
	}
	q := url.Values{"format": {"metadata"}, "metadataHeaders": headers}
	if err := c.call(ctx, http.MethodGet, "/messages/"+id, q, nil, &m); err != nil {
		return Message{}, err
	}
	return Message{ID: m.ID, ThreadID: m.ThreadID, LabelIDs: m.LabelIDs, Headers: m.Payload.Headers}, nil
}

// Search returns the ids of up to limit messages that match a Gmail search
// query, newest first. Gmail sends ids only from messages.list. The query is
// sent as given: a caller putting a stranger's words in it must check them
// first, so they can't change the search around them.
func (c *Client) Search(ctx context.Context, query string, limit int) ([]string, error) {
	if limit < 1 || limit > 500 {
		return nil, fmt.Errorf("gmail: search limit %d is outside 1 to 500", limit)
	}
	q := url.Values{"q": {query}, "maxResults": {fmt.Sprint(limit)}}
	var r struct {
		Messages []struct {
			ID string `json:"id"`
		} `json:"messages"`
	}
	if err := c.call(ctx, http.MethodGet, "/messages", q, nil, &r); err != nil {
		return nil, err
	}
	ids := make([]string, 0, len(r.Messages))
	for _, m := range r.Messages {
		ids = append(ids, m.ID)
	}
	return ids, nil
}

// ThreadFields is the partial-response mask Thread asks for, so Gmail
// sends each message's ids and labels and leaves out the snippet that
// format=minimal otherwise carries.
const ThreadFields = "messages(id,threadId,labelIds)"

// Thread returns the ids and label ids of every message in a thread, and no
// header, snippet or body.
func (c *Client) Thread(ctx context.Context, id string) ([]MessageRef, error) {
	if err := checkID(id); err != nil {
		return nil, err
	}
	q := url.Values{"format": {"minimal"}, "fields": {ThreadFields}}
	var t struct {
		Messages []MessageRef `json:"messages"`
	}
	if err := c.call(ctx, http.MethodGet, "/threads/"+id, q, nil, &t); err != nil {
		return nil, err
	}
	return t.Messages, nil
}

type modifyRequest struct {
	AddLabelIDs    []string `json:"addLabelIds,omitempty"`
	RemoveLabelIDs []string `json:"removeLabelIds,omitempty"`
}

// ModifyMessage adds and removes label ids on one message.
func (c *Client) ModifyMessage(ctx context.Context, id string, add, remove []string) error {
	if err := checkID(id); err != nil {
		return err
	}
	return c.call(ctx, http.MethodPost, "/messages/"+id+"/modify", nil, modifyRequest{add, remove}, nil)
}

// ModifyThread adds and removes label ids on every message of a thread.
func (c *Client) ModifyThread(ctx context.Context, id string, add, remove []string) error {
	if err := checkID(id); err != nil {
		return err
	}
	return c.call(ctx, http.MethodPost, "/threads/"+id+"/modify", nil, modifyRequest{add, remove}, nil)
}

// Label is a Gmail label. Type is "system" or "user".
type Label struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Type string `json:"type"`
}

// Labels lists the mailbox's labels.
func (c *Client) Labels(ctx context.Context) ([]Label, error) {
	var r struct {
		Labels []Label `json:"labels"`
	}
	if err := c.call(ctx, http.MethodGet, "/labels", nil, nil, &r); err != nil {
		return nil, err
	}
	return r.Labels, nil
}

// CreateLabel makes a user label, shown in the label list and on messages.
// Gmail answers 409 if one of that name exists.
func (c *Client) CreateLabel(ctx context.Context, name string) (Label, error) {
	body := map[string]string{"name": name, "labelListVisibility": "labelShow", "messageListVisibility": "show"}
	var l Label
	err := c.call(ctx, http.MethodPost, "/labels", nil, body, &l)
	return l, err
}
