package daemon

import (
	"runtime"

	"github.com/blaineam/enter-space/go/internal/paths"
	"github.com/blaineam/enter-space/go/internal/settings"
)

// mountRoot is where automatic mount points go, for display.
func mountRoot(p settings.Prefs) string {
	if runtime.GOOS == "windows" || runtime.GOOS == "android" {
		return ""
	}
	return paths.MountRoot(p.MountRoot)
}
