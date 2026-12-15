package entitle

import (
	"errors"
	"reflect"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/settings"
)

type mapConf map[string]map[string]string

func (c mapConf) Type(n string) (string, bool) {
	m, ok := c[n]
	return m["type"], ok
}
func (c mapConf) Get(n, k string) string { return c[n][k] }

var conf = mapConf{
	"gdrive":   {"type": "drive"},
	"dbx":      {"type": "dropbox"},
	"secret":   {"type": "crypt", "remote": "gdrive:enc"},
	"secret2":  {"type": "crypt", "remote": "secret:more"}, // crypt over crypt
	"short":    {"type": "alias", "remote": "secret2:x"},
	"chunky":   {"type": "chunker", "remote": "gdrive:"},
	"dbxcrypt": {"type": "crypt", "remote": "dbx:"},
	"both":     {"type": "union", "upstreams": "gdrive:a dbx:b:ro"},
	"mix":      {"type": "combine", "upstreams": "one=gdrive:a two=secret:"},
	"loop1":    {"type": "alias", "remote": "loop2:"},
	"loop2":    {"type": "alias", "remote": "loop1:"},
	"disk":     {"type": "local"},
	"folder":   {"type": "alias", "remote": "/home/me/stuff"},
}

func TestRoots(t *testing.T) {
	cases := map[string][]string{
		"gdrive:Photos":              {"gdrive"},
		"secret:a":                   {"gdrive"},
		"secret2:a":                  {"gdrive"},
		"short:":                     {"gdrive"},
		"chunky:":                    {"gdrive"},
		"dbxcrypt:":                  {"dbx"},
		"both:":                      {"dbx", "gdrive"},
		"mix:":                       {"gdrive"},
		"loop1:":                     nil,
		"/home/me":                   nil,
		`C:\Users\me`:                nil,
		"C:":                         nil,
		"disk:x":                     nil,
		"folder:":                    nil,
		"nope:":                      {"nope"},
		":s3,provider=AWS:bucket":    {":s3"},
		":local:/tmp":                nil,
		":crypt,remote='gdrive:x':y": {"gdrive"},
		":crypt,remote='dbx:x':y":    {"dbx"},
	}
	for spec, want := range cases {
		if got := Roots(spec, conf); !reflect.DeepEqual(got, want) && !(len(got) == 0 && len(want) == 0) {
			t.Errorf("Roots(%q) = %v, want %v", spec, got, want)
		}
	}
}

// One remote plus any number of crypt layers is free; a second real remote is paid.
func TestOneRemotePlusCryptIsFree(t *testing.T) {
	free := ""
	for _, spec := range []string{"gdrive:Photos", "secret:a", "secret2:b", "short:", "chunky:", "gdrive:other"} {
		v := Remotes(free, Roots(spec, conf), false)
		if !v.OK {
			t.Fatalf("%s should be free: %+v", spec, v)
		}
		if v.Claim != "" {
			free = v.Claim
		}
	}
	if free != "gdrive" {
		t.Fatalf("free allowance pinned to %q", free)
	}
}

func TestSecondRealRemoteIsPaid(t *testing.T) {
	v := Remotes("gdrive", Roots("dbx:x", conf), false)
	if v.OK || v.Feature != FeatureRemotes || v.Reason == "" {
		t.Fatalf("second remote should ask for the paid feature: %+v", v)
	}
	// crypt over the second remote is the second remote
	if Remotes("gdrive", Roots("dbxcrypt:", conf), false).OK {
		t.Fatal("crypt over a second remote must not slip through")
	}
	// a union of two remotes needs paid even as the very first use
	if Remotes("", Roots("both:", conf), false).OK {
		t.Fatal("a union of two accounts is two accounts")
	}
	// a combine that touches the free account only is fine
	if !Remotes("gdrive", Roots("mix:", conf), false).OK {
		t.Fatal("combine over the free account is still one account")
	}
}

func TestPaidAndLocalAndFirstUse(t *testing.T) {
	if !Remotes("gdrive", Roots("dbx:", conf), true).OK {
		t.Fatal("paid unlocks extra remotes")
	}
	if v := Remotes("", Roots("/mnt/usb", conf), false); !v.OK || v.Claim != "" {
		t.Fatalf("a local folder claims nothing: %+v", v)
	}
	if v := Remotes("", Roots("dbx:", conf), false); !v.OK || v.Claim != "dbx" {
		t.Fatalf("first use pins the account: %+v", v)
	}
}

func TestMountReadOnlyKeepsReading(t *testing.T) {
	m := settings.Mount{Remote: "dbx:"}
	if !MountReadOnly(m, "gdrive", conf, false) {
		t.Fatal("an uncovered account opens read-only, never disconnected")
	}
	if MountReadOnly(m, "gdrive", conf, true) {
		t.Fatal("paid writes")
	}
	if MountReadOnly(settings.Mount{Remote: "secret:"}, "gdrive", conf, false) {
		t.Fatal("crypt over the free account stays writable")
	}
}

// A manual job is free; every automatic trigger is paid automation; a
// versioned backup is the paid sync feature.
func TestAutomationGates(t *testing.T) {
	none := func(license.Feature) bool { return false }
	autoOnly := func(f license.Feature) bool { return f == FeatureAutomation }
	all := func(license.Feature) bool { return true }
	triggers := map[string]settings.Triggers{
		"onStart":  {OnStart: true},
		"every":    {Every: "30m"},
		"daily":    {Daily: "02:00"},
		"onVolume": {OnVolume: &settings.VolumeMatch{ID: "x"}},
	}
	for name, tr := range triggers {
		j := settings.Job{Triggers: tr}
		if !IsAutomation(tr) {
			t.Errorf("%s must count as automation", name)
		}
		if v := Job(j, none); v.OK || v.Feature != FeatureAutomation {
			t.Errorf("%s: unpaid is refused as automation: %+v", name, v)
		}
		if v := Job(j, autoOnly); !v.OK {
			t.Errorf("%s: automation paid allows it: %+v", name, v)
		}
		if v := Job(j, all); !v.OK {
			t.Errorf("%s: paid allowed: %+v", name, v)
		}
	}
	if v := Job(settings.Job{}, none); !v.OK {
		t.Fatalf("a manual job is free: %+v", v)
	}
	bk := settings.Job{Backup: &settings.BackupOptions{}}
	if v := Job(bk, none); v.OK || v.Feature != FeatureSync {
		t.Fatalf("a versioned backup is paid: %+v", v)
	}
	if v := Job(bk, autoOnly); v.OK {
		t.Fatal("automation alone does not buy backups")
	}
}

func TestFreeRemoteCooldown(t *testing.T) {
	t0 := time.Date(2026, 12, 14, 9, 0, 0, 0, time.UTC)
	p := Pin{Name: "gdrive", Since: t0}
	if _, err := Repin(p, "dbx", t0.Add(23*time.Hour)); !errors.Is(err, ErrTooSoon) {
		t.Fatalf("a change within a day must be refused: %v", err)
	}
	if np, err := Repin(p, "dbx", t0.Add(24*time.Hour)); err != nil || np.Name != "dbx" || !np.Since.Equal(t0.Add(24*time.Hour)) {
		t.Fatalf("a change after a day: %+v %v", np, err)
	}
	if np, err := Repin(p, "gdrive", t0.Add(time.Minute)); err != nil || np != p {
		t.Fatal("re-choosing the same account is a no-op")
	}
	if np, err := Repin(Pin{}, "dbx", t0); err != nil || np.Name != "dbx" {
		t.Fatal("the first pin is free")
	}
	if got := NextChange(p, t0.Add(time.Hour)); !got.Equal(t0.Add(24 * time.Hour)) {
		t.Fatalf("next change %v", got)
	}
	if !NextChange(p, t0.Add(25*time.Hour)).IsZero() {
		t.Fatal("changeable after a day")
	}
}

// Deleting the pinned account and creating another must not be a free swap.
func TestDeletedPinnedRemoteCannotBeSwappedEarly(t *testing.T) {
	t0 := time.Date(2026, 12, 14, 9, 0, 0, 0, time.UTC)
	p := Pin{Name: "gone", Since: t0}
	if got := Effective(p, conf, t0.Add(time.Hour)); got != "gone" {
		t.Fatalf("still enforced for a day, got %q", got)
	}
	if v := Remotes(Effective(p, conf, t0.Add(time.Hour)), []string{"dbx"}, false); v.OK {
		t.Fatal("another account within the day must be refused")
	}
	if got := Effective(p, conf, t0.Add(25*time.Hour)); got != "" {
		t.Fatalf("free to pin again after a day, got %q", got)
	}
	if got := Effective(Pin{Name: "gdrive", Since: t0}, conf, t0.Add(100*time.Hour)); got != "gdrive" {
		t.Fatal("an existing pinned account stays pinned")
	}
}

func TestKeptEdits(t *testing.T) {
	if !KeptEditOK([]string{"gdrive", "dbx"}, []string{"gdrive"}, true, true) {
		t.Fatal("narrowing a kept item is fine")
	}
	if KeptEditOK([]string{"gdrive"}, []string{"gdrive", "dbx"}, false, false) {
		t.Fatal("a kept item cannot reach a new account")
	}
	if KeptEditOK([]string{"gdrive"}, []string{"gdrive"}, false, true) {
		t.Fatal("a kept manual job cannot gain automation")
	}
	if !KeptEditOK([]string{"gdrive"}, []string{"gdrive"}, true, true) {
		t.Fatal("a kept scheduled job keeps its schedule")
	}
}

func TestSplitName(t *testing.T) {
	for in, want := range map[string]string{"a:b": "a", "": "", "/x": "", `C:\x`: "", "C:": "", "C:/x": "", "ab:": "ab", "x/y:z": ""} {
		if got := SplitName(in); got != want {
			t.Errorf("SplitName(%q)=%q want %q", in, got, want)
		}
	}
}

func TestFreeKeepsTwoJobs(t *testing.T) {
	none := func(license.Feature) bool { return false }
	for n, want := range map[int]bool{0: true, 1: true, 2: false, 5: false} {
		if got := MoreJobs(n, none).OK; got != want {
			t.Errorf("with %d jobs: ok=%v want %v", n, got, want)
		}
	}
	if v := MoreJobs(2, none); v.Feature != FeatureSync || v.Reason == "" {
		t.Fatalf("%+v", v)
	}
	if !MoreJobs(9, func(f license.Feature) bool { return f == FeatureSync }).OK {
		t.Fatal("paid has no limit")
	}
}

func TestManualRunOncePerDay(t *testing.T) {
	none := func(license.Feature) bool { return false }
	t0 := time.Date(2026, 12, 14, 9, 0, 0, 0, time.UTC)
	if v, _ := ManualRun(time.Time{}, t0, none); !v.OK {
		t.Fatal("the first run is free")
	}
	v, next := ManualRun(t0, t0.Add(23*time.Hour), none)
	if v.OK || v.Feature != FeatureAutomation || !next.Equal(t0.Add(24*time.Hour)) {
		t.Fatalf("within a day: %+v %v", v, next)
	}
	if v, _ := ManualRun(t0, t0.Add(24*time.Hour), none); !v.OK {
		t.Fatal("after a day it runs")
	}
	if v, _ := ManualRun(t0, t0.Add(time.Minute), func(f license.Feature) bool { return f == FeatureAutomation }); !v.OK {
		t.Fatal("paid runs as often as it likes")
	}
}
