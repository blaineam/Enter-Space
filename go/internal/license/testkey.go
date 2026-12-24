//go:build esltest

package license

// testPublicKey is one extra signing key for the Android end-to-end test, set
// with -ldflags -X. It exists only in a build made with the esltest tag, which
// build-android.sh refuses for release and Play builds.
var testPublicKey string

func init() {
	if testPublicKey != "" {
		publicKeys = append(publicKeys, testPublicKey)
	}
}
