package apns

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"sync"
	"time"
)

// Apple refuses a provider token older than an hour, and answers
// TooManyProviderTokenUpdates to one replaced more often than every 20
// minutes. A token is used for tokenRefresh, then replaced.
const (
	tokenRefresh  = 50 * time.Minute
	tokenMinAge   = 20 * time.Minute
	maxKeyFileLen = 16 << 10
)

// LoadKey reads an APNs auth key: the .p8 file Apple issues, a PEM block
// holding a PKCS #8 P-256 private key. Its errors quote neither the file nor
// the path: a key pasted where its path belongs would otherwise be printed.
func LoadKey(path string) (*ecdsa.PrivateKey, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		var pe *fs.PathError
		if errors.As(err, &pe) {
			return nil, fmt.Errorf("apns key: PILLAR_APNS_KEY_FILE: %s: %w", pe.Op, pe.Err)
		}
		return nil, errors.New("apns key: PILLAR_APNS_KEY_FILE cannot be read")
	}
	if len(b) > maxKeyFileLen {
		return nil, errors.New("apns key: file too large for a .p8 key")
	}
	return ParseKey(b)
}

// ParseKey parses a .p8 key's contents.
func ParseKey(p8 []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(p8)
	if block == nil || block.Type != "PRIVATE KEY" {
		return nil, errors.New("apns key: not a PEM PRIVATE KEY block")
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("apns key: not a PKCS #8 private key")
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok || ec.Curve != elliptic.P256() {
		return nil, errors.New("apns key: not a P-256 key")
	}
	return ec, nil
}

// Signer makes the ES256 provider tokens APNs takes in the authorization
// header, and reuses each for tokenRefresh. It never logs the key or a token.
type Signer struct {
	key           *ecdsa.PrivateKey
	keyID, teamID string
	now           func() time.Time

	mu     sync.Mutex
	token  string
	issued time.Time
}

// NewSigner returns a Signer for the key Apple issued under keyID to the
// developer team teamID.
func NewSigner(key *ecdsa.PrivateKey, keyID, teamID string) *Signer {
	return &Signer{key: key, keyID: keyID, teamID: teamID, now: time.Now}
}

// Token returns the current provider token, signing a new one when there is
// none or it is tokenRefresh old.
func (s *Signer) Token() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	if s.token != "" && now.Sub(s.issued) < tokenRefresh {
		return s.token, nil
	}
	return s.sign(now)
}

// Expired drops the token APNs called expired, unless it is younger than
// Apple's minimum, so a clock that disagrees with Apple's can't make the
// service replace it on every push.
func (s *Signer) Expired(token string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.token == token && s.now().Sub(s.issued) >= tokenMinAge {
		s.token = ""
	}
}

func (s *Signer) sign(now time.Time) (string, error) {
	enc := base64.RawURLEncoding
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": s.keyID})
	claims, _ := json.Marshal(map[string]any{"iss": s.teamID, "iat": now.Unix()})
	input := enc.EncodeToString(header) + "." + enc.EncodeToString(claims)
	sum := sha256.Sum256([]byte(input))
	r, sv, err := ecdsa.Sign(rand.Reader, s.key, sum[:])
	if err != nil {
		return "", fmt.Errorf("apns: signing the provider token: %w", err)
	}
	// JWS wants r and s as two 32-byte big-endian numbers, not ASN.1.
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	sv.FillBytes(sig[32:])
	s.token, s.issued = input+"."+enc.EncodeToString(sig), now
	return s.token, nil
}
