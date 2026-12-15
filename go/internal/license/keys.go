package license

import "crypto/ed25519"

// publicKeys are the keys whose signatures the app accepts. More than one
// allows rotation: ship a new key, keep the old one until its tokens are gone.
// The matching private key lives only in the issuer's keychain / worker secret.
var publicKeys = []string{
	"SigdiZ4tG9fr8ChOcbqfGXfmQS3iuk92VtxJw0GGdJ4", // 2026-12-10 signing key; private half in the issuer's keychain
}

// TrustedKeys is the parsed list.
func TrustedKeys() []ed25519.PublicKey {
	var out []ed25519.PublicKey
	for _, s := range publicKeys {
		if k, err := ParseKey(s); err == nil {
			out = append(out, k)
		}
	}
	return out
}
