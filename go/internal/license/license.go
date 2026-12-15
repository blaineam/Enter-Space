// Package license is the offline-verifiable unlock layer.
//
// A license is a token "ESL1.<claims>.<signature>": base64url JSON claims
// signed with Ed25519. The app only embeds public keys, so it can verify a
// token with no network and no account. Tokens are minted by the checkout
// worker (server/license-worker) after a merchant of record confirms payment,
// or by `eslkey sign` for gifts and support.
//
// The source is open: anyone can build without the check. The key unlocks the
// official, signed build and what comes with it. Nothing here phones home.
package license

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
)

// Feature is one thing a license unlocks.
type Feature string

// Paid features. FeatureAll is the lifetime bundle: it grants every feature,
// including ones added later.
const (
	FeatureAll       Feature = "all"
	FeatureTheater   Feature = "theater"
	FeaturePhotos    Feature = "photos"
	FeatureMusic     Feature = "music"
	FeatureDoppel    Feature = "doppel"
	FeatureInspector Feature = "inspector"
)

// Core paid features beyond the packs: more than one storage account, saved
// sync jobs and backups, and anything that runs by itself. "all" grants them.
const (
	FeatureRemotes    Feature = "remotes"
	FeatureSync       Feature = "sync"
	FeatureAutomation Feature = "automation"
)

// Core lists them. They are not packs, so Granted and the Packs card skip them.
var Core = []Feature{FeatureRemotes, FeatureSync, FeatureAutomation}

// Known lists every feature a token may carry, in display order.
var Known = []Feature{FeatureTheater, FeaturePhotos, FeatureMusic, FeatureDoppel, FeatureInspector}

// Product names the app a token is for; a token for another product is refused.
const Product = "enter-space-windows"

const prefix = "ESL1"

// Claims is the signed payload.
type Claims struct {
	V        int       `json:"v"`
	ID       string    `json:"id"`            // order or gift id, used for revocation
	Product  string    `json:"p"`             // always Product
	Features []Feature `json:"f"`             // granted features
	Issued   int64     `json:"iat"`           // unix seconds
	Expires  int64     `json:"exp,omitempty"` // unix seconds, 0 = never
	Holder   string    `json:"h,omitempty"`   // free text shown in the app (a name or masked email)
	KeyID    string    `json:"kid,omitempty"` // which signing key; optional hint
	Account  string    `json:"a,omitempty"`   // set by the Licensing service; its presence means the licence can be refreshed
}

// Errors callers can match.
var (
	ErrMalformed = errors.New("that is not a license key")
	ErrSignature = errors.New("the license key's signature is not valid")
	ErrProduct   = errors.New("this license key is for a different app")
	ErrExpired   = errors.New("this license key has expired")
	ErrRevoked   = errors.New("this license key was refunded or revoked")
)

var strictB64 = base64.RawURLEncoding.Strict()

func enc(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// Sign mints a token. It is used by the issuer tools and tests, never by the app.
func Sign(priv ed25519.PrivateKey, c Claims) (string, error) {
	if c.ID == "" {
		return "", errors.New("license: id is required")
	}
	c.V = 1
	c.Product = Product
	if c.Issued == 0 {
		c.Issued = time.Now().Unix()
	}
	c.Features = normalize(c.Features)
	if len(c.Features) == 0 {
		return "", errors.New("license: at least one feature is required")
	}
	body, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	payload := prefix + "." + enc(body)
	return payload + "." + enc(ed25519.Sign(priv, []byte(payload))), nil
}

// Verify checks the signature against any of keys, then the product and expiry.
// It does not consult revocations; see Revocations.
func Verify(token string, keys []ed25519.PublicKey, now time.Time) (Claims, error) {
	token = strings.TrimSpace(token)
	parts := strings.Split(token, ".")
	if len(parts) != 3 || parts[0] != prefix {
		return Claims{}, ErrMalformed
	}
	sig, err := strictB64.DecodeString(parts[2])
	if err != nil || len(sig) != ed25519.SignatureSize {
		return Claims{}, ErrMalformed
	}
	msg := []byte(parts[0] + "." + parts[1])
	ok := false
	for _, k := range keys {
		if len(k) == ed25519.PublicKeySize && ed25519.Verify(k, msg, sig) {
			ok = true
			break
		}
	}
	if !ok {
		return Claims{}, ErrSignature
	}
	raw, err := strictB64.DecodeString(parts[1])
	if err != nil {
		return Claims{}, ErrMalformed
	}
	var c Claims
	if err := json.Unmarshal(raw, &c); err != nil || c.V != 1 || c.ID == "" {
		return Claims{}, ErrMalformed
	}
	if c.Product != Product {
		return Claims{}, ErrProduct
	}
	if c.Expires != 0 && now.Unix() >= c.Expires {
		return c, ErrExpired
	}
	c.Features = normalize(c.Features)
	return c, nil
}

// normalize drops unknown and duplicate features and sorts the rest. "all"
// stays as is so features added later are covered.
func normalize(in []Feature) []Feature {
	seen := map[Feature]bool{}
	var out []Feature
	for _, f := range in {
		if seen[f] || !valid(f) {
			continue
		}
		seen[f] = true
		out = append(out, f)
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

func valid(f Feature) bool {
	if f == FeatureAll {
		return true
	}
	for _, k := range Known {
		if k == f {
			return true
		}
	}
	for _, k := range Core {
		if k == f {
			return true
		}
	}
	return false
}

// Has reports whether the claims grant f.
func (c Claims) Has(f Feature) bool {
	for _, g := range c.Features {
		if g == FeatureAll || g == f {
			return true
		}
	}
	return false
}

// Granted is every Known feature the claims grant, in display order.
func (c Claims) Granted() []Feature {
	var out []Feature
	for _, f := range Known {
		if c.Has(f) {
			out = append(out, f)
		}
	}
	return out
}

// ParseKey decodes a base64url Ed25519 public key.
func ParseKey(s string) (ed25519.PublicKey, error) {
	b, err := strictB64.DecodeString(strings.TrimSpace(s))
	if err != nil || len(b) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("license: bad public key")
	}
	return ed25519.PublicKey(b), nil
}

// EncodeKey is the inverse of ParseKey.
func EncodeKey(k ed25519.PublicKey) string { return enc(k) }
