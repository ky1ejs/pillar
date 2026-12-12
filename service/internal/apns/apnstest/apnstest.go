// Package apnstest is a fake APNs for tests: a TLS server that speaks only
// HTTP/2, as APNs does, checks each push's provider token against a key made
// in the test, and records what it accepted. The service binary never
// imports it.
package apnstest

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/apns"
)

// Made-up key and team ids, in Apple's ten-character format.
const (
	KeyID  = "ABCDE12345"
	TeamID = "TEAM123456"
)

// Key makes a new P-256 key and returns it with its .p8 encoding.
func Key(t testing.TB) (*ecdsa.PrivateKey, []byte) {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	return k, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

// Push is one request the fake received.
type Push struct {
	Device  string
	Proto   int // the HTTP major version it came over
	Header  http.Header
	Payload []byte
	Status  int // what the fake answered
}

// Reply is an answer the fake gives in place of an immediate 200. A Delay
// holds the answer back, after the push is recorded with its status, so a
// client that times out leaves a push the fake took and never heard about.
type Reply struct {
	Status int
	Reason string
	Delay  time.Duration
}

// Server is the fake. Its methods are safe to call while requests run.
type Server struct {
	*httptest.Server
	key *ecdsa.PublicKey

	mu      sync.Mutex
	pushes  []Push
	devices map[string][]Reply // queued replies for one device
	next    []Reply            // queued replies for any device
}

// New starts a fake that accepts provider tokens signed by key, and stops it
// when the test ends.
func New(t testing.TB, key *ecdsa.PublicKey) *Server {
	f := &Server{key: key, devices: map[string][]Reply{}}
	f.Server = httptest.NewUnstartedServer(http.HandlerFunc(f.serve))
	f.EnableHTTP2 = true
	f.StartTLS()
	t.Cleanup(f.Close)
	return f
}

// Client returns an apns.Client that trusts only the fake's certificate and
// sends every environment's pushes to it.
func (f *Server) Client(signer *apns.Signer, topic string) *apns.Client {
	c := apns.New(f.Server.Client(), signer, topic)
	host := f.Listener.Addr().String()
	c.Hosts = map[apns.Env]string{apns.Sandbox: host, apns.Production: host}
	return c
}

// FailDevice queues replies for pushes to one device, in order.
func (f *Server) FailDevice(device string, replies ...Reply) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.devices[device] = append(f.devices[device], replies...)
}

// FailNext queues replies for the next pushes to any device.
func (f *Server) FailNext(replies ...Reply) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.next = append(f.next, replies...)
}

// Requests returns every push received, accepted or not.
func (f *Server) Requests() []Push {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.pushes)
}

// Accepted returns the pushes answered 200 of one push type (alert or
// background), or of every type if pushType is empty.
func (f *Server) Accepted(pushType string) []Push {
	var out []Push
	for _, p := range f.Requests() {
		if p.Status == http.StatusOK && (pushType == "" || p.Header.Get("apns-push-type") == pushType) {
			out = append(out, p)
		}
	}
	return out
}

func (f *Server) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(io.LimitReader(r.Body, 8<<10))
	device, _ := strings.CutPrefix(r.URL.Path, "/3/device/")
	reply := f.reply(r, device)
	f.mu.Lock()
	f.pushes = append(f.pushes, Push{Device: device, Proto: r.ProtoMajor, Header: r.Header.Clone(), Payload: body, Status: reply.Status})
	f.mu.Unlock()
	if reply.Delay > 0 {
		select {
		case <-time.After(reply.Delay):
		case <-r.Context().Done():
			return
		}
	}
	if reply.Status == http.StatusOK {
		w.WriteHeader(http.StatusOK)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(reply.Status)
	json.NewEncoder(w).Encode(map[string]string{"reason": reply.Reason})
}

// reply checks the request as APNs would, then gives any queued reply.
func (f *Server) reply(r *http.Request, device string) Reply {
	switch {
	case r.ProtoMajor != 2:
		return Reply{Status: http.StatusHTTPVersionNotSupported, Reason: "HTTP2Required"}
	case r.Method != http.MethodPost:
		return Reply{Status: http.StatusMethodNotAllowed, Reason: "MethodNotAllowed"}
	case !apns.ValidToken(device):
		return Reply{Status: http.StatusBadRequest, Reason: "BadDeviceToken"}
	case r.Header.Get("apns-topic") == "":
		return Reply{Status: http.StatusBadRequest, Reason: "MissingTopic"}
	case !f.validToken(strings.TrimPrefix(r.Header.Get("authorization"), "bearer ")):
		return Reply{Status: http.StatusForbidden, Reason: "InvalidProviderToken"}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	var reply Reply
	if q := f.devices[device]; len(q) > 0 {
		reply, f.devices[device] = q[0], q[1:]
	} else if len(f.next) > 0 {
		reply, f.next = f.next[0], f.next[1:]
	}
	if reply.Status == 0 {
		reply.Status = http.StatusOK
	}
	return reply
}

// validToken checks an ES256 provider token's header, claims and signature.
func (f *Server) validToken(tok string) bool {
	parts := strings.Split(tok, ".")
	if len(parts) != 3 {
		return false
	}
	var header struct{ Alg, Kid string }
	var claims struct {
		Iss string
		Iat int64
	}
	if !decode(parts[0], &header) || !decode(parts[1], &claims) {
		return false
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(sig) != 64 || header.Alg != "ES256" || header.Kid != KeyID || claims.Iss != TeamID || claims.Iat == 0 {
		return false
	}
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	return ecdsa.Verify(f.key, sum[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:]))
}

func decode(part string, v any) bool {
	b, err := base64.RawURLEncoding.DecodeString(part)
	return err == nil && json.Unmarshal(b, v) == nil
}
