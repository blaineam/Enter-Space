package entitle

import (
	"reflect"
	"testing"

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

// Every automatic trigger is paid automation; every saved job is paid sync.
func TestAutomationGates(t *testing.T) {
	none := func(license.Feature) bool { return false }
	syncOnly := func(f license.Feature) bool { return f == FeatureSync }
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
		if v := Job(j, none); v.OK || v.Feature != FeatureSync {
			t.Errorf("%s: unpaid asks for sync first: %+v", name, v)
		}
		if v := Job(j, syncOnly); v.OK || v.Feature != FeatureAutomation {
			t.Errorf("%s: sync without automation is refused: %+v", name, v)
		}
		if v := Job(j, all); !v.OK {
			t.Errorf("%s: paid allowed: %+v", name, v)
		}
	}
	manual := settings.Job{}
	if IsAutomation(manual.Triggers) {
		t.Fatal("no triggers is manual")
	}
	if v := Job(manual, syncOnly); !v.OK {
		t.Fatalf("manual saved job needs sync only: %+v", v)
	}
	if v := Job(manual, none); v.OK {
		t.Fatal("saved jobs are paid")
	}
}

func TestSplitName(t *testing.T) {
	for in, want := range map[string]string{"a:b": "a", "": "", "/x": "", `C:\x`: "", "C:": "", "C:/x": "", "ab:": "ab", "x/y:z": ""} {
		if got := SplitName(in); got != want {
			t.Errorf("SplitName(%q)=%q want %q", in, got, want)
		}
	}
}
