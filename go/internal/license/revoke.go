package license

import (
	"crypto/ed25519"
	"encoding/json"
	"strings"
)

// Revocations is a signed list of refunded license ids. The worker publishes
// it; the app fetches it opportunistically and keeps the last good copy.
// A missing or unreachable list never locks anyone out.
type Revocations struct {
	Issued int64    `json:"iat"`
	IDs    []string `json:"ids"`
}

// SignRevocations produces "ESLR1.<json>.<sig>".
func SignRevocations(priv ed25519.PrivateKey, r Revocations) (string, error) {
	body, err := json.Marshal(r)
	if err != nil {
		return "", err
	}
	payload := "ESLR1." + enc(body)
	return payload + "." + enc(ed25519.Sign(priv, []byte(payload))), nil
}

// VerifyRevocations checks the signature and returns the list.
func VerifyRevocations(doc string, keys []ed25519.PublicKey) (Revocations, error) {
	parts := strings.Split(strings.TrimSpace(doc), ".")
	if len(parts) != 3 || parts[0] != "ESLR1" {
		return Revocations{}, ErrMalformed
	}
	sig, err := strictB64.DecodeString(parts[2])
	if err != nil {
		return Revocations{}, ErrMalformed
	}
	msg := []byte(parts[0] + "." + parts[1])
	for _, k := range keys {
		if len(k) == ed25519.PublicKeySize && ed25519.Verify(k, msg, sig) {
			raw, err := strictB64.DecodeString(parts[1])
			if err != nil {
				return Revocations{}, ErrMalformed
			}
			var r Revocations
			if err := json.Unmarshal(raw, &r); err != nil {
				return Revocations{}, ErrMalformed
			}
			return r, nil
		}
	}
	return Revocations{}, ErrSignature
}

// Has reports whether id is revoked.
func (r Revocations) Has(id string) bool {
	for _, x := range r.IDs {
		if x == id {
			return true
		}
	}
	return false
}
