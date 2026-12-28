//go:build !play

package ui

import (
	"strings"
	"testing"
)

// Every other edition keeps the whole window: the Play parts stay comments.
func TestDirectPage(t *testing.T) {
	code, page := get(t, "/")
	if code != 200 {
		t.Fatalf("status %d", code)
	}
	live := playOnly.ReplaceAllString(page, "")
	for _, yes := range []string{`src="packs.js"`, `src="plans.js"`, `src="freetier.js"`, "license-card", "add-backup", `data-tab="photos"`, `data-tab="inspector"`, "Syncs &amp; Backups</button>"} {
		if !strings.Contains(live, yes) {
			t.Errorf("the page lost %q", yes)
		}
	}
	if strings.Contains(live, "play.js") {
		t.Error("play.js is loaded outside the Play edition")
	}
	for _, f := range []string{"/app.js", "/packs.js", "/plans.js", "/freetier.js", "/licenses.txt"} {
		if code, _ := get(t, f); code != 200 {
			t.Errorf("%s answered %d", f, code)
		}
	}
}
