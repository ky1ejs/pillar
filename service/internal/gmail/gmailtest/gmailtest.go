// Package gmailtest is a fake Gmail API for tests: an HTTP server on
// loopback that holds messages, labels and a history log in memory and
// answers the calls package gmail makes. Tests of any service package can use
// it; the service binary never imports it.
//
// Fixtures use made-up people on example.com only.
package gmailtest

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/mail"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/ky1ejs/pillar/service/internal/gmail"
)

// AccessToken is the only bearer token the fake accepts.
const AccessToken = "fake-access-token"

// Tokens is a token.Source that always returns AccessToken.
type Tokens struct{}

// AccessToken returns the fake's token.
func (Tokens) AccessToken(context.Context) (string, error) { return AccessToken, nil }

// Message is a fixture message. Body and Snippet are held so a test can
// prove they never leave the fake.
type Message struct {
	ID, ThreadID string
	LabelIDs     []string
	Headers      []gmail.Header
	Snippet      string
	Body         string
}

// Call is one request the fake received.
type Call struct {
	Method, Path string
	Query        string
}

type record struct {
	id            uint64
	ref           gmail.MessageRef // the message as it was after the change
	added         bool
	labelsAdded   []string
	labelsRemoved []string
}

// Server is the fake. Its methods are safe to call while requests run.
type Server struct {
	*httptest.Server

	mu         sync.Mutex
	messages   map[string]*Message
	labels     []gmail.Label
	history    []record
	historyID  uint64
	oldestKept uint64 // a start id below this answers 404
	fail       []int  // statuses for the next requests, in order
	calls      []Call
	// PageSize is the most history records one page holds.
	PageSize int
}

// New starts a fake with Gmail's system labels and no messages, and stops it
// when the test ends.
func New(t testing.TB) *Server {
	f := &Server{messages: map[string]*Message{}, historyID: 1000, PageSize: 100}
	for _, id := range []string{"INBOX", "UNREAD", "STARRED", "IMPORTANT", "SENT", "DRAFT", "SPAM", "TRASH"} {
		f.labels = append(f.labels, gmail.Label{ID: id, Name: id, Type: "system"})
	}
	mux := http.NewServeMux()
	const p = "/gmail/v1/users/me"
	mux.HandleFunc("GET "+p+"/profile", f.profile)
	mux.HandleFunc("GET "+p+"/history", f.listHistory)
	mux.HandleFunc("GET "+p+"/messages", f.search)
	mux.HandleFunc("GET "+p+"/messages/{id}", f.getMessage)
	mux.HandleFunc("GET "+p+"/threads/{id}", f.getThread)
	mux.HandleFunc("POST "+p+"/messages/{id}/modify", f.modifyMessage)
	mux.HandleFunc("POST "+p+"/threads/{id}/modify", f.modifyThread)
	mux.HandleFunc("GET "+p+"/labels", f.listLabels)
	mux.HandleFunc("POST "+p+"/labels", f.createLabel)
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.calls = append(f.calls, Call{r.Method, r.URL.Path, r.URL.RawQuery})
		var status int
		if len(f.fail) > 0 {
			status, f.fail = f.fail[0], f.fail[1:]
		}
		f.mu.Unlock()
		switch {
		case r.Header.Get("Authorization") != "Bearer "+AccessToken:
			writeError(w, http.StatusUnauthorized, "authError")
		case status != 0:
			writeError(w, status, "")
		default:
			mux.ServeHTTP(w, r)
		}
	}))
	t.Cleanup(f.Close)
	return f
}

// BaseURL is the fake's equivalent of gmail.BaseURL.
func (f *Server) BaseURL() string { return f.URL + "/gmail/v1/users/me" }

// GmailClient returns a gmail.Client wired to the fake.
func (f *Server) GmailClient() *gmail.Client {
	return gmail.New(f.Server.Client(), f.BaseURL(), Tokens{})
}

// Deliver adds a message, as mail arriving or being sent, and logs a
// messageAdded record.
func (f *Server) Deliver(m Message) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if m.ThreadID == "" {
		m.ThreadID = m.ID
	}
	m.LabelIDs = slices.Clone(m.LabelIDs)
	f.messages[m.ID] = &m
	ref := gmail.MessageRef{ID: m.ID, ThreadID: m.ThreadID, LabelIDs: slices.Clone(m.LabelIDs)}
	f.log(record{added: true, ref: ref})
}

// Expire makes every start id older than the current history id stale, as
// Gmail does once it drops old history: history.list answers 404 for them.
func (f *Server) Expire() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.oldestKept = f.historyID
}

// FailNext makes the next len(statuses) requests answer those statuses, in
// order, such as 429 or 503.
func (f *Server) FailNext(statuses ...int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.fail = append(f.fail, statuses...)
}

// HistoryID is the mailbox's current history id.
func (f *Server) HistoryID() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strconv.FormatUint(f.historyID, 10)
}

// Calls returns every request so far.
func (f *Server) Calls() []Call {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.calls)
}

// RenameLabel changes a label's name while preserving its ID.
func (f *Server) RenameLabel(id, name string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for i := range f.labels {
		if f.labels[i].ID == id {
			f.labels[i].Name = name
			return
		}
	}
}

// Labels returns a message's current label ids.
func (f *Server) Labels(id string) []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	if m := f.messages[id]; m != nil {
		return slices.Clone(m.LabelIDs)
	}
	return nil
}

// log appends a record under a new history id. f.mu is held.
func (f *Server) log(r record) {
	f.historyID++
	r.id = f.historyID
	f.history = append(f.history, r)
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, reason string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	e := map[string]any{"code": status, "message": http.StatusText(status)}
	if reason != "" {
		e["errors"] = []map[string]string{{"reason": reason}}
	}
	_ = json.NewEncoder(w).Encode(map[string]any{"error": e})
}

func (f *Server) profile(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	writeJSON(w, map[string]string{"emailAddress": "me@example.com", "historyId": strconv.FormatUint(f.historyID, 10)})
}

func (f *Server) listHistory(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	start, err := strconv.ParseUint(q.Get("startHistoryId"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalidArgument")
		return
	}
	offset := 0
	if pt := q.Get("pageToken"); pt != "" {
		if offset, err = strconv.Atoi(pt); err != nil {
			writeError(w, http.StatusBadRequest, "invalidArgument")
			return
		}
	}
	types := q["historyTypes"]
	f.mu.Lock()
	defer f.mu.Unlock()
	if start < f.oldestKept {
		writeError(w, http.StatusNotFound, "notFound")
		return
	}
	var out []map[string]any
	for _, h := range f.history {
		if h.id <= start {
			continue
		}
		rec := map[string]any{"id": strconv.FormatUint(h.id, 10)}
		switch {
		case h.added && (len(types) == 0 || slices.Contains(types, "messageAdded")):
			rec["messagesAdded"] = []any{map[string]any{"message": h.ref}}
		case h.labelsAdded != nil && (len(types) == 0 || slices.Contains(types, "labelAdded")):
			rec["labelsAdded"] = []any{map[string]any{"message": h.ref, "labelIds": h.labelsAdded}}
		case h.labelsRemoved != nil && (len(types) == 0 || slices.Contains(types, "labelRemoved")):
			rec["labelsRemoved"] = []any{map[string]any{"message": h.ref, "labelIds": h.labelsRemoved}}
		default:
			continue
		}
		out = append(out, rec)
	}
	resp := map[string]any{"historyId": strconv.FormatUint(f.historyID, 10)}
	if offset < len(out) {
		end := min(offset+f.PageSize, len(out))
		resp["history"] = out[offset:end]
		if end < len(out) {
			resp["nextPageToken"] = strconv.Itoa(end)
		}
	}
	writeJSON(w, resp)
}

func (f *Server) getMessage(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	if q.Get("format") != "metadata" {
		// The service must never ask for a body.
		writeError(w, http.StatusBadRequest, "fake only serves format=metadata")
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	m := f.messages[r.PathValue("id")]
	if m == nil {
		writeError(w, http.StatusNotFound, "notFound")
		return
	}
	// Gmail matches metadataHeaders without regard to case, so a message's
	// "List-ID" answers a request for "List-Id".
	headers := []gmail.Header{}
	for _, h := range m.Headers {
		if slices.ContainsFunc(q["metadataHeaders"], func(n string) bool { return strings.EqualFold(n, h.Name) }) {
			headers = append(headers, h)
		}
	}
	writeJSON(w, map[string]any{
		"id": m.ID, "threadId": m.ThreadID, "labelIds": m.LabelIDs, "snippet": m.Snippet,
		"historyId": strconv.FormatUint(f.historyID, 10),
		"payload":   map[string]any{"mimeType": "multipart/alternative", "headers": headers},
	})
}

// sentToRe is the one search the fake understands: sent mail to, copied to
// or blind-copied to one address. Any other query answers 400, so a change to
// the query the service sends fails its tests rather than matching nothing.
var sentToRe = regexp.MustCompile(`^in:sent \{to:(\S+) cc:(\S+) bcc:(\S+)\}$`)

func (f *Server) search(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	sm := sentToRe.FindStringSubmatch(q.Get("q"))
	if sm == nil || sm[1] != sm[2] || sm[1] != sm[3] {
		writeError(w, http.StatusBadRequest, "fake only searches in:sent {to:A cc:A bcc:A}")
		return
	}
	limit, err := strconv.Atoi(q.Get("maxResults"))
	if err != nil || limit < 1 {
		writeError(w, http.StatusBadRequest, "invalidArgument")
		return
	}
	addr := strings.ToLower(sm[1])
	f.mu.Lock()
	defer f.mu.Unlock()
	ids := []string{}
	for id, m := range f.messages {
		if slices.Contains(m.LabelIDs, "SENT") && sentTo(m, addr) {
			ids = append(ids, id)
		}
	}
	slices.Sort(ids)
	out := []map[string]string{}
	for _, id := range ids[:min(limit, len(ids))] {
		out = append(out, map[string]string{"id": id, "threadId": f.messages[id].ThreadID})
	}
	resp := map[string]any{"resultSizeEstimate": len(out)}
	if len(out) > 0 {
		resp["messages"] = out
	}
	writeJSON(w, resp)
}

// sentTo reports whether addr is among a message's To, Cc or Bcc addresses.
func sentTo(m *Message, addr string) bool {
	for _, h := range m.Headers {
		if !slices.Contains([]string{"to", "cc", "bcc"}, strings.ToLower(h.Name)) {
			continue
		}
		list, err := mail.ParseAddressList(h.Value)
		if err != nil {
			continue
		}
		for _, a := range list {
			if strings.EqualFold(a.Address, addr) {
				return true
			}
		}
	}
	return false
}

func (f *Server) getThread(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	if q.Get("format") != "minimal" || q.Get("fields") != gmail.ThreadFields {
		// format=minimal alone carries each message's snippet; the service
		// must ask for ids and labels only.
		writeError(w, http.StatusBadRequest, "fake only serves format=minimal with fields="+gmail.ThreadFields)
		return
	}
	id := r.PathValue("id")
	f.mu.Lock()
	defer f.mu.Unlock()
	var msgs []gmail.MessageRef
	for _, m := range f.messages {
		if m.ThreadID == id {
			msgs = append(msgs, gmail.MessageRef{ID: m.ID, ThreadID: m.ThreadID, LabelIDs: slices.Clone(m.LabelIDs)})
		}
	}
	if msgs == nil {
		writeError(w, http.StatusNotFound, "notFound")
		return
	}
	slices.SortFunc(msgs, func(a, b gmail.MessageRef) int { return strings.Compare(a.ID, b.ID) })
	writeJSON(w, map[string]any{"messages": msgs})
}

type modifyBody struct {
	Add    []string `json:"addLabelIds"`
	Remove []string `json:"removeLabelIds"`
}

// apply changes one message's labels and logs the change. f.mu is held.
func (f *Server) apply(m *Message, b modifyBody) {
	var added, removed []string
	for _, l := range b.Add {
		if !slices.Contains(m.LabelIDs, l) {
			m.LabelIDs = append(m.LabelIDs, l)
			added = append(added, l)
		}
	}
	for _, l := range b.Remove {
		if i := slices.Index(m.LabelIDs, l); i >= 0 {
			m.LabelIDs = slices.Delete(m.LabelIDs, i, i+1)
			removed = append(removed, l)
		}
	}
	ref := gmail.MessageRef{ID: m.ID, ThreadID: m.ThreadID, LabelIDs: slices.Clone(m.LabelIDs)}
	if added != nil {
		f.log(record{labelsAdded: added, ref: ref})
	}
	if removed != nil {
		f.log(record{labelsRemoved: removed, ref: ref})
	}
}

// decodeModify reads a modify body and checks every label id exists. f.mu
// is held.
func (f *Server) decodeModify(w http.ResponseWriter, r *http.Request) (modifyBody, bool) {
	var b modifyBody
	if err := json.NewDecoder(r.Body).Decode(&b); err != nil {
		writeError(w, http.StatusBadRequest, "invalidArgument")
		return b, false
	}
	for _, id := range append(slices.Clone(b.Add), b.Remove...) {
		if !slices.ContainsFunc(f.labels, func(l gmail.Label) bool { return l.ID == id }) {
			writeError(w, http.StatusBadRequest, "invalidArgument")
			return b, false
		}
	}
	return b, true
}

func (f *Server) modifyMessage(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	m := f.messages[r.PathValue("id")]
	if m == nil {
		writeError(w, http.StatusNotFound, "notFound")
		return
	}
	b, ok := f.decodeModify(w, r)
	if !ok {
		return
	}
	f.apply(m, b)
	writeJSON(w, map[string]any{"id": m.ID, "threadId": m.ThreadID, "labelIds": m.LabelIDs})
}

func (f *Server) modifyThread(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	id := r.PathValue("id")
	var ids []string
	for mid, m := range f.messages {
		if m.ThreadID == id {
			ids = append(ids, mid)
		}
	}
	if ids == nil {
		writeError(w, http.StatusNotFound, "notFound")
		return
	}
	b, ok := f.decodeModify(w, r)
	if !ok {
		return
	}
	slices.Sort(ids)
	for _, mid := range ids {
		f.apply(f.messages[mid], b)
	}
	writeJSON(w, map[string]any{"id": id})
}

func (f *Server) listLabels(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	writeJSON(w, map[string]any{"labels": f.labels})
}

func (f *Server) createLabel(w http.ResponseWriter, r *http.Request) {
	var b struct {
		Name string `json:"name"`
	}
	if err := json.NewDecoder(r.Body).Decode(&b); err != nil || b.Name == "" {
		writeError(w, http.StatusBadRequest, "invalidArgument")
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if slices.ContainsFunc(f.labels, func(l gmail.Label) bool { return l.Name == b.Name }) {
		writeError(w, http.StatusConflict, "duplicate")
		return
	}
	l := gmail.Label{ID: fmt.Sprintf("Label_%d", len(f.labels)+1), Name: b.Name, Type: "user"}
	f.labels = append(f.labels, l)
	writeJSON(w, l)
}
