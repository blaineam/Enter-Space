package rclone

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Every rclone backend that rclone itself rates Tier 1, 2 or 3 must be compiled into the app
// (the owner's rule, 2026-10-16). The imports in rclone.go are a hand-kept list, so a backend added
// upstream (Drime, Shade, Huawei Drive were) silently never reaches the Add Remote form until it is
// listed. This reads the fork's own tier data (docs/data/backends/*.yaml) and fails on any gap.
func TestEveryTier1To3BackendIsCompiledIn(t *testing.T) {
	dir := os.Getenv("RCLONE_FORK_DIR")
	if dir == "" {
		dir = filepath.Join("..", "..", "..", "rclone-fork") // the layout of the Enter Space checkout
	}
	files, _ := filepath.Glob(filepath.Join(dir, "docs", "data", "backends", "*.yaml"))
	if len(files) == 0 {
		t.Skipf("no rclone tier data under %s (set RCLONE_FORK_DIR to the fork checkout)", dir)
	}
	src, err := os.ReadFile("rclone.go")
	if err != nil {
		t.Fatal(err)
	}
	var missing []string
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		var backend, tier string
		for _, line := range strings.Split(string(data), "\n") {
			switch {
			case strings.HasPrefix(line, "backend:"):
				backend = strings.ToLower(strings.TrimSpace(strings.TrimPrefix(line, "backend:")))
			case strings.HasPrefix(line, "tier:"):
				tier = strings.TrimSpace(strings.TrimPrefix(line, "tier:"))
			}
		}
		if backend == "" || (tier != "Tier 1" && tier != "Tier 2" && tier != "Tier 3") {
			continue
		}
		if !strings.Contains(string(src), `"github.com/rclone/rclone/backend/`+backend+`"`) {
			missing = append(missing, backend+" ("+tier+")")
		}
	}
	if len(missing) > 0 {
		t.Errorf("Tier 1-3 backends missing from the imports in rclone.go: %s", strings.Join(missing, ", "))
	}
}
