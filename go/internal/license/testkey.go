//go:build esltest

package license

// testPublicKey is one extra signing key for the Android end-to-end test, set
// with -ldflags -X. It exists only in a build made with the esltest tag, which
// build-android.sh refuses for release and Play builds. The tag also turns on
// the settings in developer.go, for trying the app against the practice service.
var testPublicKey string

func init() {
	developer = true
	if testPublicKey != "" {
		publicKeys = append(publicKeys, testPublicKey)
	}
}
