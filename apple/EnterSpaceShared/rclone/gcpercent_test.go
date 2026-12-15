package rclone

import "testing"

// The framework initialises with frequent collection; the app goes back to
// what the process asked for.
func TestGCPercent(t *testing.T) {
	for gogc, want := range map[string]int{"": 100, "off": -1, "50": 50, "200": 200, "nonsense": 100} {
		if got := gcPercent(gogc); got != want {
			t.Errorf("gcPercent(%q) = %d, want %d", gogc, got, want)
		}
	}
}
