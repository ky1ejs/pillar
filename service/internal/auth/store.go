// Package auth holds the service's Google sign-in: the sealed refresh token
// on disk, the exchange of the app's one-time server code for it, and the
// token source that hands the Gmail client access tokens.
//
// Nothing in this package logs or returns a code, a token or an address.
package auth

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// The one secret the service keeps on disk: the Google refresh token that
// sign-in obtained (NFR-10). Modelled on homelab's gmail-mcp/store.go.
//
// It is sealed with AES-256-GCM under PILLAR_TOKEN_KEY, which comes from the
// environment, while the sealed file lives on the data volume. A copy of one
// without the other (a stray backup of the volume, say) is not a credential.
//
// The account is bound in as additional authenticated data, so a token sealed
// for one mailbox can't be presented as another's by editing the JSON.

var (
	// ErrNoToken means no token has been stored yet: nobody has signed in.
	ErrNoToken = errors.New("no Google token stored: sign in from the app")
	// ErrTokenAccount means the stored token belongs to an account other than
	// the allowed one.
	ErrTokenAccount = errors.New("the stored Google token belongs to a different account than PILLAR_GOOGLE_ACCOUNT")
	// ErrTokenUnreadable means the file can't be opened with this key: a
	// wrong PILLAR_TOKEN_KEY, or the file was altered.
	ErrTokenUnreadable = errors.New("cannot decrypt the stored Google token: wrong PILLAR_TOKEN_KEY, or the file was altered")
)

const tokenFileVersion = 1

type tokenFile struct {
	Version int       `json:"version"`
	Account string    `json:"account"`
	Scope   string    `json:"scope"`
	Sealed  string    `json:"sealed"`
	SavedAt time.Time `json:"saved_at"`
}

// Store is the sealed refresh-token file.
type Store struct {
	path string
	key  []byte
	// allowed, if not empty, is the only account Load returns a token for.
	allowed string
}

// NewStore returns a store at path, sealed under key (32 bytes). allowed, if
// not empty, is the only account whose token Load returns.
func NewStore(path string, key []byte, allowed string) (*Store, error) {
	if len(key) != 32 {
		return nil, errors.New("token key must be 32 bytes")
	}
	return &Store{path: path, key: key, allowed: normalizeAccount(allowed)}, nil
}

// ParseKey reads a 32-byte key written as base64 (openssl rand -base64 32)
// or as 64 hex digits.
func ParseKey(raw string) ([]byte, error) {
	raw = strings.TrimSpace(raw)
	var key []byte
	var err error
	if len(raw) == 64 {
		key, err = hex.DecodeString(raw)
	} else {
		key, err = base64.StdEncoding.DecodeString(raw)
	}
	if err != nil || len(key) != 32 {
		return nil, errors.New("must be 32 bytes, as base64 or hex (openssl rand -base64 32)")
	}
	return key, nil
}

func normalizeAccount(a string) string { return strings.ToLower(strings.TrimSpace(a)) }

func aad(account string) []byte {
	return []byte("pillar/google-refresh-token/v1/" + normalizeAccount(account))
}

func (s *Store) gcm() (cipher.AEAD, error) {
	block, err := aes.NewCipher(s.key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

// Save seals refreshToken for account and writes it temp-then-rename, mode
// 0600, so a crash mid-write leaves the old token, never half of a new one.
func (s *Store) Save(account, refreshToken, scope string) error {
	account = normalizeAccount(account)
	if account == "" {
		return errors.New("token store: no account to bind the token to")
	}
	if s.allowed != "" && account != s.allowed {
		return ErrTokenAccount
	}
	aead, err := s.gcm()
	if err != nil {
		return err
	}
	nonce := make([]byte, aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return err
	}
	sealed := aead.Seal(nonce, nonce, []byte(refreshToken), aad(account))
	body, err := json.MarshalIndent(tokenFile{
		Version: tokenFileVersion,
		Account: account,
		Scope:   scope,
		Sealed:  base64.RawURLEncoding.EncodeToString(sealed),
		SavedAt: time.Now().UTC(),
	}, "", "  ")
	if err != nil {
		return err
	}

	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".google-token-*.tmp")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name()) // a no-op once renamed
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(append(body, '\n')); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), s.path)
}

// Load returns the stored account and refresh token. It returns ErrNoToken
// when nothing is stored, ErrTokenAccount when the token is for an account
// other than the allowed one, and ErrTokenUnreadable for a wrong key or an
// altered file.
func (s *Store) Load() (account, refreshToken string, err error) {
	raw, err := os.ReadFile(s.path)
	if errors.Is(err, os.ErrNotExist) {
		return "", "", ErrNoToken
	}
	if err != nil {
		return "", "", err
	}
	var f tokenFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return "", "", fmt.Errorf("%w (not valid JSON)", ErrTokenUnreadable)
	}
	if f.Version != tokenFileVersion {
		return "", "", fmt.Errorf("token file has unsupported version %d", f.Version)
	}
	account = normalizeAccount(f.Account)
	if s.allowed != "" && account != s.allowed {
		return "", "", ErrTokenAccount
	}
	sealed, err := base64.RawURLEncoding.DecodeString(f.Sealed)
	if err != nil {
		return "", "", ErrTokenUnreadable
	}
	aead, err := s.gcm()
	if err != nil {
		return "", "", err
	}
	if len(sealed) < aead.NonceSize() {
		return "", "", ErrTokenUnreadable
	}
	plain, err := aead.Open(nil, sealed[:aead.NonceSize()], sealed[aead.NonceSize():], aad(account))
	if err != nil {
		return "", "", ErrTokenUnreadable
	}
	return account, string(plain), nil
}
