package license

import (
	"crypto/ed25519"
	"os"
	"testing"
)

// developer is true in tests and in builds made with the esltest tag (see
// testkey.go). Only then do the ESL_* and LICENSING_ENV settings below count: a
// released build always uses the live service and trusts its keys alone.
var developer = testing.Testing()

// devSetting reads an environment setting that is for development only.
func devSetting(name string) string {
	if !developer {
		return ""
	}
	return os.Getenv(name)
}

// URLOverride is ESL_LICENSING_URL, the base URL of another licensing service.
func URLOverride() string { return devSetting("ESL_LICENSING_URL") }

// SandboxKey is the extra signing key a sandboxed run may trust
// (ESL_TEST_LICENSE_PUBKEY), so end-to-end tests can mint their own licences.
func SandboxKey() (ed25519.PublicKey, error) {
	return ParseKey(devSetting("ESL_TEST_LICENSE_PUBKEY"))
}
