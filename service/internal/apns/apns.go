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
	"net/http/httptrace"
	"net/url"
	"regexp"
	"strconv"
	"sync/atomic"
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
// collapse id is the message id, so a repeat replaces the earlier alert in
// Notification Centre rather than adding a second; it is still presented,
// and can sound, again.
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
// the device token. written says whether any of the request may have reached
// APNs: its headers had begun to go out on the connection.
type transportError struct {
	err     error
	written bool
}

func (e *transportError) Error() string { return "apns: " + e.err.Error() }
func (e *transportError) Unwrap() error { return e.err }

// Class is what an APNs error is about, which decides what the service does
// with it.
type Class int

const (
	// Passing: the network or APNs itself (unreachable, idle connection,
	// 429, 5xx). Back off and try again; never counts against the message.
	Passing Class = iota
	// Device: the device token is dead or not for this app. Drop the device,
	// carry on with the others, never fail the message.
	Device
	// Service: the service's key, token or settings. Neither the message nor
	// the device is at fault: back off, log at error, never count.
	Service
	// Message: this push's payload or headers. Sending it again fails the
	// same way, so it counts toward the message's attempts.
	Message
	// Unknown: a reason this table doesn't know. It is that device's failure
	// for this push, not the message's; a run of them disables the device.
	Unknown
)

// reasons classifies APNs's documented reasons ("Handling notification
// responses from APNs" in Apple's documentation).
var reasons = map[string]Class{
	// The device token.
	"BadDeviceToken":         Device,
	"DeviceTokenNotForTopic": Device,
	"Unregistered":           Device,
	"ExpiredToken":           Device,
	// The service's credentials and settings.
	"InvalidProviderToken":      Service,
	"ExpiredProviderToken":      Service,
	"MissingProviderToken":      Service,
	"UnrelatedKeyIdInToken":     Service,
	"BadCertificate":            Service,
	"BadCertificateEnvironment": Service,
	"Forbidden":                 Service,
	"BadTopic":                  Service,
	"TopicDisallowed":           Service,
	"BadPath":                   Service,
	"MethodNotAllowed":          Service,
	"MissingDeviceToken":        Service,
	// This push's payload or headers.
	"PayloadEmpty":      Message,
	"PayloadTooLarge":   Message,
	"BadMessageId":      Message,
	"BadCollapseId":     Message,
	"BadExpirationDate": Message,
	"BadPriority":       Message,
	"InvalidPushType":   Message,
	"DuplicateHeaders":  Message,
	"MissingTopic":      Message,
	// APNs or the connection.
	"IdleTimeout":                 Passing,
	"TooManyRequests":             Passing,
	"TooManyProviderTokenUpdates": Passing,
	"InternalServerError":         Passing,
	"ServiceUnavailable":          Passing,
	"Shutdown":                    Passing,
}

// MaybeDelivered reports whether err, from Send, leaves it unknown whether
// APNs took the push: the request had begun to go out and no answer was read
// (a timeout, a reset connection, a context cancelled mid-send). Every other
// error from Send is certain: either APNs answered, which is an *Error, or
// the failure came before any of the request was written (a dial, DNS or TLS
// handshake failure, the egress allow list, signing, a context cancelled
// before sending), so APNs never saw it.
func MaybeDelivered(err error) bool {
	var te *transportError
	return errors.As(err, &te) && te.written
}

// Classify says what err, from Send, is about. A reason in the table decides;
// with an unknown reason the status does where it can (410 the device, 403
// the service, 429 and 5xx passing); anything else is Unknown. A push that got
// no answer is Passing, and any other failure before sending (signing, an
// unknown environment) is Service.
func Classify(err error) Class {
	var e *Error
	if !errors.As(err, &e) {
		var te *transportError
		if errors.As(err, &te) {
			return Passing
		}
		return Service
	}
	if c, ok := reasons[e.Reason]; ok {
		return c
	}
	switch {
	case e.Status == http.StatusGone:
		return Device
	case e.Status == http.StatusForbidden:
		return Service
	case e.Status == http.StatusTooManyRequests, e.Status >= 500:
		return Passing
	}
	return Unknown
}

// Send sends p to one device. Classify says what an error is about.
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
		return &transportError{err: errors.New("building the request failed")}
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
	// The transport reports when it starts writing the request's headers.
	// Until then nothing of this push has left the service, so APNs can't
	// have taken it; after it, a failure with no answer may hide a push APNs
	// took (MaybeDelivered).
	var written atomic.Bool
	req = req.WithContext(httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
		WroteHeaderField: func(string, []string) { written.Store(true) },
		WroteHeaders:     func() { written.Store(true) },
	}))
	resp, err := c.http.Do(req)
	if err != nil {
		// A *url.Error prints the URL, and the URL holds the device token.
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return &transportError{err: err, written: written.Load()}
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
	if e.Reason == "ExpiredProviderToken" || e.Reason == "InvalidProviderToken" {
		// A fresh token may help; Expired keeps to Apple's 20-minute minimum.
		c.signer.Expired(tok)
	}
	return e
}
