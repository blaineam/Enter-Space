//go:build e2e && !windows

package daemon_test

import (
	"testing"

	"github.com/blaineam/enter-space/go/internal/client"
)

func cloudDrives(t *testing.T, _ *client.Client, _ string, _ func() status) {
	t.Skip("the built-in drive is Windows-only")
}

func cloudApps(t *testing.T, _ *client.Client, _ string, _ func() status) {
	t.Skip("the built-in drive is Windows-only")
}
