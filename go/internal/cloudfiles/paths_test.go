package cloudfiles

import (
	"strings"
	"testing"
)

func TestPathsFromCallbacks(t *testing.T) {
	root := `C:\Users\runneradmin\Cloud`
	// What GetLongPathName does: only paths that exist are expanded.
	exists := map[string]string{
		`C:\Users\RUNNER~1`:               `C:\Users\runneradmin`,
		`C:\Users\RUNNER~1\Cloud`:         `C:\Users\runneradmin\Cloud`,
		`C:\Users\RUNNER~1\Cloud\LONGF~1`: `C:\Users\runneradmin\Cloud\Long folder`,
	}
	long := func(p string) string {
		if l, ok := exists[p]; ok {
			return l
		}
		return p
	}
	for in, want := range map[string]string{
		`C:\Users\RUNNER~1\Cloud`:                       "",
		`C:\Users\RUNNER~1\Cloud\LONGF~1`:               "Long folder",
		`C:\Users\RUNNER~1\Cloud\LONGF~1\new name.txt`:  "Long folder/new name.txt",
		`C:\Users\RUNNER~1\Cloud\not yet there\a~b.txt`: "not yet there/a~b.txt",
	} {
		got, ok := relativeTo(root, expand(in, long))
		if !ok || got != want {
			t.Errorf("%s → %q %v, want %q", in, got, ok, want)
		}
	}
	for _, outside := range []string{`C:\Users\runneradmin\CloudOther\x`, `D:\x`, `C:\Users\runneradmin`} {
		if _, ok := relativeTo(root, outside); ok {
			t.Errorf("%s counted as inside", outside)
		}
	}
	if r, ok := relativeTo(root, strings.ToUpper(root)+`\A\b`); !ok || r != "A/b" {
		t.Errorf("case: %q %v", r, ok)
	}
}
