package daemon

import (
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/jobs"
	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/settings"
	"github.com/rclone/rclone/fs/config"
)

func freeDaemon(t *testing.T) (*Daemon, ed25519.PrivateKey) {
	t.Helper()
	d, priv := licenseDaemon(t)
	st, err := settings.Open(filepath.Join(t.TempDir(), "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	d.store = st
	// rclone's config is process-global: give the test its own remotes.
	data := config.LoadedData()
	for _, n := range []string{"gdrive", "dbx", "secret", "dbxcrypt"} {
		data.DeleteSection(n)
	}
	set := func(n, k, v string) { data.SetValue(n, k, v) }
	set("gdrive", "type", "drive")
	set("dbx", "type", "dropbox")
	set("secret", "type", "crypt")
	set("secret", "remote", "gdrive:enc")
	set("dbxcrypt", "type", "crypt")
	set("dbxcrypt", "remote", "dbx:")
	t.Cleanup(func() {
		for _, n := range []string{"gdrive", "dbx", "secret", "dbxcrypt"} {
			data.DeleteSection(n)
		}
	})
	return d, priv
}

func grant(t *testing.T, d *Daemon, priv ed25519.PrivateKey, fs ...license.Feature) {
	t.Helper()
	tok, err := license.Sign(priv, license.Claims{ID: "t-" + string(fs[0]), Features: fs, Expires: time.Now().Add(time.Hour).Unix()})
	if err != nil {
		t.Fatal(err)
	}
	if err := d.lic.Activate(tok); err != nil {
		t.Fatal(err)
	}
}

func post(h http.HandlerFunc, body string) (int, map[string]any) {
	rec := httptest.NewRecorder()
	h(rec, httptest.NewRequest("POST", "/x", strings.NewReader(body)))
	var out map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

// One remote plus a crypt layer on it is free; a second real remote is the paywall.
func TestFreeTierRemoteCounting(t *testing.T) {
	d, _ := freeDaemon(t)
	claim := func(spec string) error {
		_, err := d.store.Update(func(s *settings.Settings) error { return d.claimInto(s, spec) })
		return err
	}
	for _, spec := range []string{"gdrive:Photos", "secret:a", "gdrive:other", "/mnt/usb"} {
		if err := claim(spec); err != nil {
			t.Fatalf("%s should be free: %v", spec, err)
		}
	}
	if got := d.store.Get().Prefs.FreeRemote; got != "gdrive" {
		t.Fatalf("pinned %q", got)
	}
	for _, spec := range []string{"dbx:", "dbxcrypt:x"} {
		var g gateError
		if err := claim(spec); !errors.As(err, &g) || g.v.Feature != license.FeatureRemotes {
			t.Fatalf("%s should be paid: %v", spec, err)
		}
	}
}

func TestSecondRemoteMountIs402AndPaidUnlocks(t *testing.T) {
	d, priv := freeDaemon(t)
	_, _ = d.store.Update(func(s *settings.Settings) error { s.Prefs.FreeRemote = "gdrive"; return nil })
	code, body := post(d.createMount, `{"name":"Dropbox","remote":"dbx:"}`)
	if code != http.StatusPaymentRequired || body["feature"] != "remotes" || body["paywall"] != true || body["buyUrl"] == "" {
		t.Fatalf("second remote mount: %d %v", code, body)
	}
	// an existing drive on an uncovered account opens read-only, never disconnected
	if !d.readOnlyMount(settings.Mount{Remote: "dbx:"}) || d.readOnlyMount(settings.Mount{Remote: "secret:"}) {
		t.Fatal("read-only fallback wrong")
	}
	grant(t, d, priv, license.FeatureAll)
	if d.readOnlyMount(settings.Mount{Remote: "dbx:"}) {
		t.Fatal("paid drives write")
	}
	if v := d.configGate("dropbox", nil); !v.OK {
		t.Fatalf("paid may configure more accounts: %+v", v)
	}
}

func TestConfigGate(t *testing.T) {
	d, _ := freeDaemon(t)
	if v := d.configGate("dropbox", nil); v.OK {
		t.Fatal("a second storage account in the config is paid")
	}
	if v := d.configGate("crypt", map[string]string{"remote": "gdrive:x"}); !v.OK {
		t.Fatalf("crypt over the first account is free: %+v", v)
	}
	_, _ = d.store.Update(func(s *settings.Settings) error { s.Prefs.FreeRemote = "gdrive"; return nil })
	if v := d.configGate("crypt", map[string]string{"remote": "dbx:x"}); v.OK {
		t.Fatal("crypt over a second account is paid")
	}
	if v := d.configGate("local", nil); !v.OK {
		t.Fatal("local is free")
	}
}

// Every automation gate: saved jobs, each trigger, and the run-time check.
func TestJobAndAutomationGates(t *testing.T) {
	d, priv := freeDaemon(t)
	manual := `{"name":"j","kind":"copy","source":"gdrive:a","dest":"/tmp/x","enabled":true}`
	triggers := map[string]string{
		"onStart":  `"triggers":{"onStart":true}`,
		"every":    `"triggers":{"every":"30m"}`,
		"daily":    `"triggers":{"daily":"02:00"}`,
		"onVolume": `"triggers":{"onVolume":{"id":"X"}}`,
	}
	// unpaid: saved jobs are the paid sync feature
	if code, b := post(d.createJob, manual); code != 402 || b["feature"] != "sync" {
		t.Fatalf("unpaid manual job: %d %v", code, b)
	}
	for name, tr := range triggers {
		if code, b := post(d.createJob, strings.TrimSuffix(manual, "}")+","+tr+"}"); code != 402 || b["feature"] != "sync" {
			t.Fatalf("%s unpaid: %d %v", name, code, b)
		}
	}
	// sync without automation: every automatic trigger is still refused, by create and by update
	grant(t, d, priv, license.FeatureSync)
	for name, tr := range triggers {
		body := strings.TrimSuffix(manual, "}") + "," + tr + "}"
		if code, b := post(d.createJob, body); code != 402 || b["feature"] != "automation" {
			t.Fatalf("%s create with sync only: %d %v", name, code, b)
		}
		req := httptest.NewRequest("PUT", "/api/jobs/abc", strings.NewReader(body))
		req.SetPathValue("id", "abc")
		rec := httptest.NewRecorder()
		d.updateJob(rec, req)
		if rec.Code != 402 || !strings.Contains(rec.Body.String(), "automation") {
			t.Fatalf("%s update with sync only: %d %s", name, rec.Code, rec.Body)
		}
	}
	// run-time: a manual run is fine, an automatic one is not
	j := settings.Job{ID: "a", Source: "gdrive:a", Dest: "/tmp/x", Triggers: settings.Triggers{Every: "1h"}}
	if err := d.jobAllowed(j, "manual"); err != nil {
		t.Fatalf("manual run with sync: %v", err)
	}
	for _, reason := range []string{"schedule", "start", "volume"} {
		if err := d.jobAllowed(j, reason); err == nil {
			t.Fatalf("automatic run (%s) without automation must be refused", reason)
		}
	}
	// a job over a second storage account is refused at run time without remotes
	_, _ = d.store.Update(func(s *settings.Settings) error { s.Prefs.FreeRemote = "gdrive"; return nil })
	if err := d.jobAllowed(settings.Job{Source: "dbx:", Dest: "/tmp/x"}, "manual"); err == nil {
		t.Fatal("a second account's job must be refused")
	}
	grant(t, d, priv, license.FeatureAll)
	if err := d.jobAllowed(j, "schedule"); err != nil {
		t.Fatalf("paid automatic run: %v", err)
	}
}

// The runner refuses with ErrNotEntitled so the scheduler stays quiet.
func TestRunnerRefusesWithNotEntitled(t *testing.T) {
	d, _ := freeDaemon(t)
	err := jobs.NotEntitled{Err: d.jobAllowed(settings.Job{Source: "gdrive:", Dest: "/x"}, "manual")}
	if !errors.Is(err, jobs.ErrNotEntitled) {
		t.Fatal("must unwrap to ErrNotEntitled")
	}
	var pw paywallError
	if !errors.As(err, &pw) || pw.v.Feature != license.FeatureSync {
		t.Fatalf("paywall details lost: %v", err)
	}
}
