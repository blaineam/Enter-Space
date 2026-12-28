package ui

import (
	"io"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/blaineam/enter-space/go/internal/license"
)

func get(t *testing.T, path string) (int, string) {
	t.Helper()
	rec := httptest.NewRecorder()
	Handler().ServeHTTP(rec, httptest.NewRequest("GET", path, nil))
	b, _ := io.ReadAll(rec.Result().Body)
	return rec.Code, string(b)
}

func edition(t *testing.T, name string) {
	t.Helper()
	old := license.Distribution
	license.Distribution = name
	t.Cleanup(func() { license.Distribution = old })
}

// The Play page has no tab, card, button or script for anything that edition
// lacks, and app.js still finds every element it looks up unconditionally.
func TestPlayPage(t *testing.T) {
	edition(t, "play")
	code, page := get(t, "/")
	if code != 200 {
		t.Fatalf("status %d", code)
	}
	for _, no := range []string{"packs.js", "plans.js", "freetier.js", "license-card", "add-backup", `data-tab="photos"`, `data-tab="music"`,
		`data-tab="theater"`, `data-tab="doppel"`, `data-tab="inspector"`, `id="photos"`, `id="inspector"`, "wemiller.com", "schedule,", "Backups", "<!--"} {
		if strings.Contains(page, no) {
			t.Errorf("the Play page has %q", no)
		}
	}
	for _, yes := range []string{`src="app.js"`, `src="play.js"`, `data-tab="drives"`, ">Syncs</button>", `id="add-sync"`, `id="syncs-lede"`, `id="portal-pick"`,
		`id="portal-other"`, `data-tab="portal"`, `data-tab="remotes"`, `id="pref-mobiledata"`, `id="pref-charging"`, `id="quit"`, "</html>"} {
		if strings.Count(page, yes) != 1 {
			t.Errorf("the Play page has %q %d times", yes, strings.Count(page, yes))
		}
	}
	for _, f := range []string{"/packs.js", "/plans.js", "/freetier.js", "/packs.test.mjs", "/index.html"} {
		if code, _ := get(t, f); code != 404 {
			t.Errorf("%s answered %d in the Play edition", f, code)
		}
	}
	for f := range playFiles {
		if code, _ := get(t, f); code != 200 {
			t.Errorf("%s answered %d", f, code)
		}
	}
}
