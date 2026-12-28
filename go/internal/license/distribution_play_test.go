//go:build play

package license

import "testing"

// go test -tags play ./internal/license -run TestPlayTag
func TestPlayTag(t *testing.T) {
	if !NoPurchases() {
		t.Fatal("the play build tag must make a build with nothing to buy")
	}
}
