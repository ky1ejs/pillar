// Package apns sends pushes to Apple's push service (APNs) over HTTP/2 with
// token-based auth: an ES256 provider token signed with the .p8 key Apple
// issues (Signer).
//
// It builds two pushes and nothing else (FOUNDING.md, FR-5, FR-33, NFR-5):
// an alert holding only a message id, its interruption level and a fixed
// placeholder title, and a silent background push with no payload beyond
// content-available. No mail content passes through Apple.
//
// Its errors carry APNs's status and reason only, never a device token, the
// provider token or the key.
package apns

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"time"
)

// Env is the APNs environment a device token belongs to: a development
// build's tokens are sandbox tokens, a TestFlight or App Store build's are
// production tokens.
type Env string

const (
	Sandbox    Env = "sandbox"
	Production Env = "production"
)

// Hosts are APNs's hosts for each environment. Both are on the egress allow
// list.
var Hosts = map[Env]string{
	Production: "api.push.apple.com",
	Sandbox:    "api.sandbox.push.apple.com",
}

// DefaultTopic is the app's bundle ID, which APNs takes as the topic.
const DefaultTopic = "dev.kylejs.pillar"

// AlertTitle is the placeholder every alert carries. The app's notification
// service extension replaces it with the sender and subject, which it fetches
// from Gmail itself (FR-6).
const AlertTitle = "New mail"

// How long APNs keeps trying to deliver to a device that is offline. A stale
// alert is worth less than none; a sync push only needs to beat the next
// app open.
const (
	alertExpiry = 24 * time.Hour
	syncExpiry  = time.Hour
)

// Push is one push: its APNs headers and its JSON payload.
type Push struct {
	Type       string // apns-push-type: alert or background
	Priority   int    // apns-priority: 10 sends at once, 5 when it suits the device
	Expiration time.Time
	CollapseID string // apns-collapse-id, empty for none
	Payload    []byte
}

// Alert is the push for a message that notifies. Its payload holds the
// message id and, in aps, the interruption level, mutable-content (so the
// extension runs) and the placeholder title: nothing from the mail. The
// collapse id is the message id, so a repeat replaces the alert on the phone
// rather than adding a second.
func Alert(messageID string, timeSensitive bool, now time.Time) Push {
	level := "active"
	if timeSensitive {
		level = "time-sensitive"
	}
	payload, _ := json.Marshal(map[string]any{
		"aps": map[string]any{
			"alert":              map[string]string{"title": AlertTitle},
			"mutable-content":    1,
			"interruption-level": level,
		},
		"message_id": messageID,
	})
	return Push{Type: "alert", Priority: 10, Expiration: now.Add(alertExpiry), CollapseID: messageID, Payload: payload}
}

// Sync is the silent push that starts a background sync on the phone
// (FR-33). APNs requires priority 5 for a background push.
func Sync(now time.Time) Push {
	return Push{Type: "background", Priority: 5, Expiration: now.Add(syncExpiry), Payload: []byte(`{"aps":{"content-available":1}}`)}
}

// tokenRe matches a device token as the app sends it: hex, 32 bytes today,
// with room for Apple to lengthen it.
var tokenRe = regexp.MustCompile(`^([0-9a-f]{2}){32,100}$`)

// ValidToken reports whether t is a lower-case hex device token. Send
// refuses any other, so a token can't steer the request's path.
func ValidToken(t string) bool { return tokenRe.MatchString(t) }

// TokenHash is how logs name a device token: the first 8 hex digits of its
// SHA-256. A token is an identifier, not a secret, but logs don't need it.
func TokenHash(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:4])
}

// Client sends pushes. Use New.
type Client struct {
	http   *http.Client
	signer *Signer
	topic  string
	// Hosts overrides the package's Hosts; tests point it at a fake.
	Hosts map[Env]string
}

// New returns a client that sends through hc, which is egress.NewClient() in
// production, for the app whose bundle ID is topic.
func New(hc *http.Client, signer *Signer, topic string) *Client {
	return &Client{http: hc, signer: signer, topic: topic, Hosts: Hosts}
}

// Error is an answer from APNs other than 200.
type Error struct {
	Status int
	Reason string // APNs's reason, such as BadDeviceToken
}

func (e *Error) Error() string { return fmt.Sprintf("apns: %d %s", e.Status, e.Reason) }

// transportError is a push that got no answer, without the URL, which holds
// the device token.
type transportError struct{ err error }

func (e *transportError) Error() string { return "apns: " + e.err.Error() }
func (e *transportError) Unwrap() error { return e.err }

// DeviceGone reports whether APNs refused the device token itself: it is no
// longer valid for the topic (410), or is not a token for this environment
// (BadDeviceToken). The token should be dropped; it says nothing about the
// message.
func DeviceGone(err error) bool {
	var e *Error
	return errors.As(err, &e) && (e.Status == http.StatusGone || e.Reason == "BadDeviceToken")
}

// MessageRefused reports whether APNs refused this push's payload or
// headers: a 400 that is not about the device or the service's own settings
// (topic, path), or a 413. Sending the same push again will fail the same way.
func MessageRefused(err error) bool {
	var e *Error
	if !errors.As(err, &e) || DeviceGone(err) {
		return false
	}
	switch e.Reason {
	case "BadTopic", "MissingTopic", "TopicDisallowed", "DeviceTokenNotForTopic", "BadPath", "MissingDeviceToken":
		return false // the service's settings, not the message
	}
	return e.Status == http.StatusBadRequest || e.Status == http.StatusRequestEntityTooLarge
}

// Send sends p to one device. Any error that is neither DeviceGone nor
// MessageRefused is a passing failure, of the network, of APNs (429, 5xx), or
// of the service's key or settings (403 and the like): worth trying again
// later, and nothing to do with this message.
func (c *Client) Send(ctx context.Context, env Env, device string, p Push) error {
	host := c.Hosts[env]
	if host == "" {
		return fmt.Errorf("apns: unknown environment %q", env)
	}
	if !ValidToken(device) {
		return &Error{Status: http.StatusBadRequest, Reason: "BadDeviceToken"}
	}
	tok, err := c.signer.Token()
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://"+host+"/3/device/"+device, bytes.NewReader(p.Payload))
	if err != nil {
		return &transportError{errors.New("building the request failed")}
	}
	req.Header.Set("authorization", "bearer "+tok)
	req.Header.Set("apns-topic", c.topic)
	req.Header.Set("apns-push-type", p.Type)
	req.Header.Set("apns-priority", strconv.Itoa(p.Priority))
	req.Header.Set("apns-expiration", strconv.FormatInt(p.Expiration.Unix(), 10))
	if p.CollapseID != "" {
		req.Header.Set("apns-collapse-id", p.CollapseID)
	}
	req.Header.Set("content-type", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		// A *url.Error prints the URL, and the URL holds the device token.
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return &transportError{err}
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		io.Copy(io.Discard, io.LimitReader(resp.Body, 4<<10))
		return nil
	}
	var body struct {
		Reason string `json:"reason"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 4<<10)).Decode(&body)
	e := &Error{Status: resp.StatusCode, Reason: body.Reason}
	if e.Reason == "ExpiredProviderToken" {
		c.signer.Expired(tok)
	}
	return e
}
