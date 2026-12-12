package apns

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"strings"
	"testing"
	"time"
)

func testSigner(t *testing.T, now *time.Time) *Signer {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	s := NewSigner(k, "ABCDE12345", "TEAM123456")
	s.now = func() time.Time { return *now }
	return s
}

func TestProviderTokenIsES256(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	s := testSigner(t, &now)
	tok, err := s.Token()
	if err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(tok, ".")
	if len(parts) != 3 {
		t.Fatalf("token has %d parts", len(parts))
	}
	var header map[string]string
	var claims map[string]any
	for i, v := range []any{&header, &claims} {
		b, err := base64.RawURLEncoding.DecodeString(parts[i])
		if err != nil || json.Unmarshal(b, v) != nil {
			t.Fatalf("part %d does not decode", i)
		}
	}
	if len(header) != 2 || header["alg"] != "ES256" || header["kid"] != "ABCDE12345" {
		t.Errorf("header = %v", header)
	}
	if len(claims) != 2 || claims["iss"] != "TEAM123456" || claims["iat"] != float64(now.Unix()) {
		t.Errorf("claims = %v", claims)
	}
	sig, _ := base64.RawURLEncoding.DecodeString(parts[2])
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if len(sig) != 64 || !ecdsa.Verify(&s.key.PublicKey, sum[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Error("signature does not verify")
	}
}

// TestProviderTokenRefresh keeps a token between 20 and 60 minutes old:
// reused before 50 minutes, replaced at 50, and dropped on APNs's word only
// once it is 20 minutes old.
func TestProviderTokenRefresh(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	s := testSigner(t, &now)
	first, _ := s.Token()

	now = now.Add(49 * time.Minute)
	if tok, _ := s.Token(); tok != first {
		t.Error("token replaced before 50 minutes")
	}
	now = now.Add(time.Minute)
	second, _ := s.Token()
	if second == first {
		t.Error("token not replaced at 50 minutes")
	}

	now = now.Add(10 * time.Minute)
	s.Expired(second)
	if tok, _ := s.Token(); tok != second {
		t.Error("a 10-minute-old token was replaced: Apple refuses updates more often than every 20 minutes")
	}
	now = now.Add(10 * time.Minute)
	s.Expired(first) // an older token's expiry doesn't touch the current one
	if tok, _ := s.Token(); tok != second {
		t.Error("an old token's expiry replaced the current one")
	}
	s.Expired(second)
	if tok, _ := s.Token(); tok == second {
		t.Error("a 20-minute-old token APNs called expired was kept")
	}
}

func TestParseKeyRefusesOtherKeys(t *testing.T) {
	for _, p8 := range []string{"", "not pem", "-----BEGIN EC PRIVATE KEY-----\nAAAA\n-----END EC PRIVATE KEY-----\n"} {
		if _, err := ParseKey([]byte(p8)); err == nil {
			t.Errorf("%q parsed", p8)
		}
	}
}
