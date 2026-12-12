package gmail_test

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"
	"testing"

	"github.com/ky1ejs/pillar/service/internal/gmail"
	"github.com/ky1ejs/pillar/service/internal/gmail/gmailtest"
	"github.com/ky1ejs/pillar/service/internal/token"
)

func fixture(id string, labels ...string) gmailtest.Message {
	return gmailtest.Message{
		ID: id, ThreadID: "t-" + id, LabelIDs: labels,
		Headers: []gmail.Header{
			{Name: "From", Value: "Ada Example <ada@example.com>"},
			{Name: "To", Value: "me@example.com"},
			{Name: "Subject", Value: "Lunch on Friday"},
			{Name: "X-Secret", Value: "not asked for"},
		},
		Snippet: "Shall we meet at noon", Body: "Shall we meet at noon by the fountain?",
	}
}

func TestHistoryPagesFromAStartID(t *testing.T) {
	ctx := context.Background()
	f := gmailtest.New(t)
	f.PageSize = 2
	start := f.HistoryID()
	for _, id := range []string{"m1", "m2", "m3"} {
		f.Deliver(fixture(id, "INBOX"))
	}
	c := f.GmailClient()
	var got []string
	page := ""
	for {
		p, err := c.History(ctx, start, page, "messageAdded")
		if err != nil {
			t.Fatal(err)
		}
		for _, h := range p.History {
			for _, a := range h.MessagesAdded {
				got = append(got, a.Message.ID)
			}
		}
		if p.HistoryID != f.HistoryID() {
			t.Errorf("page history id = %s, want %s", p.HistoryID, f.HistoryID())
		}
		if page = p.NextPageToken; page == "" {
			break
		}
	}
	if !slices.Equal(got, []string{"m1", "m2", "m3"}) {
		t.Errorf("history = %v", got)
	}
	if id, err := c.Profile(ctx); err != nil || id != f.HistoryID() {
		t.Errorf("profile = %q, %v", id, err)
	}
}

func TestMetadataReadsOnlyTheNamedHeaders(t *testing.T) {
	f := gmailtest.New(t)
	f.Deliver(fixture("m1", "INBOX", "UNREAD"))
	m, err := f.GmailClient().Metadata(context.Background(), "m1", "From", "Subject")
	if err != nil {
		t.Fatal(err)
	}
	if m.ThreadID != "t-m1" || !m.HasLabel("UNREAD") || m.Header("from") != "Ada Example <ada@example.com>" || m.Header("Subject") != "Lunch on Friday" {
		t.Errorf("message = %+v", m)
	}
	if m.Header("X-Secret") != "" || len(m.Headers) != 2 {
		t.Errorf("headers = %v, want From and Subject only", m.Headers)
	}
	for _, c := range f.Calls() {
		if strings.HasSuffix(c.Path, "/messages/m1") && !strings.Contains(c.Query, "format=metadata") {
			t.Errorf("message read without format=metadata: %s", c.Query)
		}
	}
}

func TestModifyAndLabels(t *testing.T) {
	ctx := context.Background()
	f := gmailtest.New(t)
	c := f.GmailClient()
	f.Deliver(gmailtest.Message{ID: "a1", ThreadID: "t1", LabelIDs: []string{"INBOX", "UNREAD"}})
	f.Deliver(gmailtest.Message{ID: "a2", ThreadID: "t1", LabelIDs: []string{"INBOX"}})

	l, err := c.CreateLabel(ctx, "Snoozed")
	if err != nil || l.ID == "" || l.Type != "user" {
		t.Fatalf("create = %+v, %v", l, err)
	}
	var api *gmail.APIError
	if _, err := c.CreateLabel(ctx, "Snoozed"); !errors.As(err, &api) || api.Status != http.StatusConflict {
		t.Errorf("duplicate label: err = %v, want 409", err)
	}
	labels, err := c.Labels(ctx)
	if err != nil || !slices.Contains(labels, l) {
		t.Errorf("labels = %v, %v; want it to hold %v", labels, err, l)
	}

	if err := c.ModifyMessage(ctx, "a1", nil, []string{"UNREAD"}); err != nil {
		t.Fatal(err)
	}
	if got := f.Labels("a1"); !slices.Equal(got, []string{"INBOX"}) {
		t.Errorf("a1 labels = %v", got)
	}
	if err := c.ModifyThread(ctx, "t1", []string{l.ID}, []string{"INBOX"}); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"a1", "a2"} {
		if got := f.Labels(id); !slices.Equal(got, []string{l.ID}) {
			t.Errorf("%s labels = %v, want [%s]", id, got, l.ID)
		}
	}
	if err := c.ModifyMessage(ctx, "nope", []string{"STARRED"}, nil); !gmail.IsNotFound(err) {
		t.Errorf("modify of a missing message: err = %v, want 404", err)
	}
}

func TestErrors(t *testing.T) {
	ctx := context.Background()
	f := gmailtest.New(t)
	c := f.GmailClient()

	start := f.HistoryID()
	f.Deliver(fixture("m1", "INBOX"))
	f.Expire()
	if _, err := c.History(ctx, start, ""); !gmail.IsNotFound(err) || gmail.Retryable(err) {
		t.Errorf("stale start id: err = %v, want a 404 that is not retried", err)
	}

	for _, status := range []int{http.StatusTooManyRequests, http.StatusServiceUnavailable} {
		f.FailNext(status)
		_, err := c.Labels(ctx)
		var api *gmail.APIError
		if !errors.As(err, &api) || api.Status != status || !gmail.Retryable(err) {
			t.Errorf("%d: err = %v, want a retryable APIError", status, err)
		}
	}

	if _, err := c.Metadata(ctx, "../settings/filters"); err == nil {
		t.Error("an id with a path in it was sent")
	}

	signedOut := gmail.New(http.DefaultClient, f.BaseURL(), token.None{})
	if _, err := signedOut.Labels(ctx); !errors.Is(err, token.ErrSignedOut) || gmail.Retryable(err) {
		t.Errorf("signed out: err = %v", err)
	}

	f.Close()
	_, err := c.History(ctx, start, "")
	if err == nil || !gmail.Retryable(err) {
		t.Errorf("server gone: err = %v, want retryable", err)
	}
	if err != nil && strings.Contains(err.Error(), "startHistoryId") {
		t.Errorf("error carries the query: %v", err)
	}
}

func TestSearchFindsSentMailToAnAddress(t *testing.T) {
	ctx := context.Background()
	f := gmailtest.New(t)
	f.Deliver(gmailtest.Message{ID: "s1", LabelIDs: []string{"SENT"}, Headers: []gmail.Header{{Name: "To", Value: "Ada <ada@example.com>, bo@example.com"}}})
	f.Deliver(gmailtest.Message{ID: "s2", LabelIDs: []string{"SENT"}, Headers: []gmail.Header{{Name: "Cc", Value: "ada@example.com"}}})
	f.Deliver(gmailtest.Message{ID: "i1", LabelIDs: []string{"INBOX"}, Headers: []gmail.Header{{Name: "To", Value: "cy@example.com"}}})
	c := f.GmailClient()
	q := func(a string) string { return "in:sent {to:" + a + " cc:" + a + " bcc:" + a + "}" }
	for addr, want := range map[string][]string{"ada@example.com": {"s1"}, "bo@example.com": {"s1"}, "cy@example.com": {}} {
		ids, err := c.Search(ctx, q(addr), 1)
		if err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(ids, want) {
			t.Errorf("search for %s = %v, want %v", addr, ids, want)
		}
	}
	calls := f.Calls()
	last := calls[len(calls)-1]
	if last.Path != "/gmail/v1/users/me/messages" || !strings.Contains(last.Query, "maxResults=1") || !strings.Contains(last.Query, "q=in%3Asent") {
		t.Errorf("request = %s?%s", last.Path, last.Query)
	}
	if _, err := c.Search(ctx, "from:anyone", 1); err == nil {
		t.Error("the fake answered a query it doesn't understand")
	}
	for _, n := range []int{0, 501} {
		if _, err := c.Search(ctx, q("ada@example.com"), n); err == nil {
			t.Errorf("Search with limit %d succeeded", n)
		}
	}
}

func TestThreadReturnsIDsAndLabelsOnly(t *testing.T) {
	ctx := context.Background()
	f := gmailtest.New(t)
	m1 := fixture("a1", "INBOX")
	m1.ThreadID = "t1"
	m2 := fixture("a2", "SENT")
	m2.ThreadID = "t1"
	f.Deliver(m1)
	f.Deliver(m2)
	f.Deliver(fixture("other", "INBOX"))
	c := f.GmailClient()
	got, err := c.Thread(ctx, "t1")
	if err != nil {
		t.Fatal(err)
	}
	want := []gmail.MessageRef{{ID: "a1", ThreadID: "t1", LabelIDs: []string{"INBOX"}}, {ID: "a2", ThreadID: "t1", LabelIDs: []string{"SENT"}}}
	if len(got) != 2 || got[0].ID != want[0].ID || !slices.Equal(got[1].LabelIDs, want[1].LabelIDs) {
		t.Errorf("thread = %+v, want %+v", got, want)
	}
	last := f.Calls()[len(f.Calls())-1]
	if !strings.Contains(last.Query, "format=minimal") || !strings.Contains(last.Query, "fields=messages%28id%2CthreadId%2ClabelIds%29") {
		t.Errorf("query = %s; want format=minimal with the fields mask", last.Query)
	}
	if _, err := c.Thread(ctx, "missing"); !gmail.IsNotFound(err) {
		t.Errorf("missing thread: %v, want 404", err)
	}
	if _, err := c.Thread(ctx, "../labels"); err == nil {
		t.Error("a path in a thread id was sent")
	}
}
