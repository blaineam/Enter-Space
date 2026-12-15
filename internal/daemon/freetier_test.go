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
	grant(t, d, priv, license.FeatureAll)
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

// Every automation gate: each trigger on create and update, and at run time.
// Manual jobs are free, but the one-account limit still applies to them.
func TestJobAndAutomationGates(t *testing.T) {
	d, priv := freeDaemon(t)
	manual := `{"name":"j","kind":"copy","source":"gdrive:a","dest":"/tmp/x","enabled":true}`
	triggers := map[string]string{
		"onStart":  `"triggers":{"onStart":true}`,
		"every":    `"triggers":{"every":"30m"}`,
		"daily":    `"triggers":{"daily":"02:00"}`,
		"onVolume": `"triggers":{"onVolume":{"id":"X"}}`,
	}
	if _, err := d.store.Update(func(s *settings.Settings) error {
		s.Prefs.FreeTierSeen = true
		s.Jobs = []settings.Job{{ID: "abc", Name: "j", Kind: settings.KindCopy, Source: "gdrive:a", Dest: "/tmp/x"}}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	for name, tr := range triggers {
		body := strings.TrimSuffix(manual, "}") + "," + tr + "}"
		if code, b := post(d.createJob, body); code != 402 || b["feature"] != "automation" {
			t.Fatalf("%s create unpaid: %d %v", name, code, b)
		}
		req := httptest.NewRequest("PUT", "/api/jobs/abc", strings.NewReader(body))
		req.SetPathValue("id", "abc")
		rec := httptest.NewRecorder()
		d.updateJob(rec, req)
		if rec.Code != 402 || !strings.Contains(rec.Body.String(), "automation") {
			t.Fatalf("%s update unpaid: %d %s", name, rec.Code, rec.Body)
		}
	}
	// run-time: manual is free, anything a trigger starts is not
	j := settings.Job{ID: "a", Source: "gdrive:a", Dest: "/tmp/x", Triggers: settings.Triggers{Every: "1h"}}
	if err := d.jobAllowed(j, "manual"); err != nil {
		t.Fatalf("manual run: %v", err)
	}
	for _, reason := range []string{"schedule", "start", "drive USB", "daily"} {
		if err := d.jobAllowed(j, reason); err == nil {
			t.Fatalf("automatic run (%s) must be refused", reason)
		}
		if err := d.jobAllowed(settings.Job{ID: "b", Source: "gdrive:a", Dest: "/tmp/x"}, reason); err == nil {
			t.Fatalf("a run started by a trigger (%s) is automation even if the job lists none", reason)
		}
	}
	// a backup is the paid sync feature, even by hand
	bk := settings.Job{ID: "k", Source: "gdrive:a", Dest: "/tmp/x", Backup: &settings.BackupOptions{}}
	if err := d.jobAllowed(bk, "manual"); err == nil {
		t.Fatal("a backup is paid")
	}
	// the remote limit applies to a manual job: one account, the other side local
	_, _ = d.store.Update(func(s *settings.Settings) error { s.Prefs.FreeRemote = "gdrive"; return nil })
	if err := d.jobAllowed(settings.Job{ID: "m", Source: "dbx:", Dest: "/tmp/x"}, "manual"); err == nil {
		t.Fatal("a second account's job must be refused")
	}
	if err := d.jobAllowed(settings.Job{ID: "m", Source: "dbx:", Dest: "gdrive:"}, "manual"); err == nil {
		t.Fatal("a job between two accounts must be refused")
	}
	if err := d.jobAllowed(settings.Job{ID: "m", Source: "secret:x", Dest: "gdrive:y"}, "manual"); err != nil {
		t.Fatalf("one account with a crypt layer, source and destination: %v", err)
	}
	grant(t, d, priv, license.FeatureAll)
	if err := d.jobAllowed(j, "schedule"); err != nil {
		t.Fatalf("paid automatic run: %v", err)
	}
	if err := d.jobAllowed(bk, "manual"); err != nil {
		t.Fatalf("paid backup: %v", err)
	}
}

// Whatever existed before the free tier keeps working and cannot be used to add new paid things.
func TestKeptItemsKeepWorking(t *testing.T) {
	d, _ := freeDaemon(t)
	_, _ = d.store.Update(func(s *settings.Settings) error {
		s.Mounts = []settings.Mount{{ID: "m1", Name: "old", Remote: "dbx:"}}
		s.Jobs = []settings.Job{{ID: "j1", Name: "old", Kind: settings.KindCopy, Source: "dbx:", Dest: "/x", Triggers: settings.Triggers{Daily: "02:00"}, Backup: validBackup()}}
		s.Prefs.FreeRemote, s.Prefs.FreeRemoteSince = "gdrive", now()
		return nil
	})
	d.keepExisting()
	d.keepExisting() // runs once only
	if len(d.store.Get().Prefs.Kept) != 2 {
		t.Fatalf("kept = %v", d.store.Get().Prefs.Kept)
	}
	_, _ = d.store.Update(func(s *settings.Settings) error {
		s.Jobs = append(s.Jobs, settings.Job{ID: "new", Source: "dbx:", Dest: "/x"})
		return nil
	})
	d.keepExisting()
	if kept := d.store.Get().Prefs.Kept; len(kept) != 2 {
		t.Fatalf("kept = %v (a job added later must not be kept)", kept)
	}
	if err := d.jobAllowed(settings.Job{ID: "j1", Source: "dbx:", Dest: "/x", Triggers: settings.Triggers{Daily: "02:00"}, Backup: validBackup()}, "schedule"); err != nil {
		t.Fatalf("a kept scheduled backup on a second account keeps running: %v", err)
	}
	if d.hideMount(settings.Mount{ID: "m1", Remote: "dbx:"}) {
		t.Fatal("a kept drive is never hidden")
	}
	if err := d.jobAllowed(settings.Job{ID: "new", Source: "dbx:", Dest: "/x"}, "manual"); err == nil {
		t.Fatal("a new job on a second account is not kept")
	}
	// editing a kept item may not widen it
	req := httptest.NewRequest("PUT", "/api/jobs/j1", strings.NewReader(`{"name":"old","kind":"copy","source":"dbx:","dest":"gdrive:","triggers":{"daily":"02:00"}}`))
	req.SetPathValue("id", "j1")
	rec := httptest.NewRecorder()
	d.updateJob(rec, req)
	_ = rec // gdrive is the free account, so this edit is a new account for the item: refused
	if rec.Code != 402 {
		t.Fatalf("kept item reaching a new account: %d %s", rec.Code, rec.Body)
	}
}

// The free account can change once a day, not more.
func TestFreeRemoteChangeOnceADay(t *testing.T) {
	d, _ := freeDaemon(t)
	clock := time.Date(2026, 12, 14, 9, 0, 0, 0, time.UTC)
	old := now
	now = func() time.Time { return clock }
	t.Cleanup(func() { now = old })
	put := func(name string) (int, map[string]any) {
		rec := httptest.NewRecorder()
		d.putFreeRemote(rec, httptest.NewRequest("PUT", "/api/free-remote", strings.NewReader(`{"name":"`+name+`"}`)))
		var out map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &out)
		return rec.Code, out
	}
	_, _ = d.store.Update(func(s *settings.Settings) error { return d.claimInto(s, "gdrive:") })
	clock = clock.Add(time.Hour)
	if code, b := put("dbx"); code != 429 || b["retryAt"] == nil {
		t.Fatalf("a change an hour after pinning: %d %v", code, b)
	}
	if code, _ := put("dbxcrypt"); code != 429 {
		t.Fatal("a crypt layer over the other account is the other account")
	}
	if code, _ := put("nonsense:::"); code == 200 {
		t.Fatal("not a real account")
	}
	clock = clock.Add(24 * time.Hour)
	if code, b := put("dbxcrypt"); code != 200 || b["freeRemote"] != "dbx" {
		t.Fatalf("after a day, through a crypt name: %d %v", code, b)
	}
	clock = clock.Add(2 * time.Hour)
	if code, _ := put("gdrive"); code != 429 {
		t.Fatal("and once a day again")
	}
}

// The Google Play build is the free tier only: no purchase, no key entry, no link.
func TestPlayBuildHasNothingToBuy(t *testing.T) {
	d, priv := freeDaemon(t)
	license.Distribution = "play"
	t.Cleanup(func() { license.Distribution = "direct" })
	_, _ = d.store.Update(func(s *settings.Settings) error { s.Prefs.FreeRemote = "gdrive"; return nil })
	code, b := post(d.createMount, `{"name":"x","remote":"dbx:"}`)
	if code != 402 || b["store"] != "play" || b["buyUrl"] != nil {
		t.Fatalf("play paywall: %d %v", code, b)
	}
	tok, _ := license.Sign(priv, license.Claims{ID: "p", Features: []license.Feature{license.FeatureAll}, Expires: time.Now().Add(time.Hour).Unix()})
	if rec := call(d.putLicense, "PUT", `{"key":"`+tok+`"}`); rec.Code != 404 {
		t.Fatalf("a Play build refuses a licence key: %d", rec.Code)
	}
	for _, h := range []http.HandlerFunc{d.postCheckout, d.postClaim, d.postRedeem} {
		if rec := call(h, "POST", `{}`); rec.Code != 404 {
			t.Fatalf("play purchase route answered %d", rec.Code)
		}
	}
	doc := d.licenseDoc()
	if !doc.Play || doc.BuyURL != "" || doc.Purchases || len(doc.Catalog) != 0 {
		t.Fatalf("play license doc: %+v", doc)
	}
}

// The runner refuses with ErrNotEntitled so the scheduler stays quiet.
func TestRunnerRefusesWithNotEntitled(t *testing.T) {
	d, _ := freeDaemon(t)
	err := jobs.NotEntitled{Err: d.jobAllowed(settings.Job{Source: "gdrive:", Dest: "/x", Triggers: settings.Triggers{Every: "1h"}}, "schedule")}
	if !errors.Is(err, jobs.ErrNotEntitled) {
		t.Fatal("must unwrap to ErrNotEntitled")
	}
	var pw paywallError
	if !errors.As(err, &pw) || pw.v.Feature != license.FeatureAutomation {
		t.Fatalf("paywall details lost: %v", err)
	}
}

func validBackup() *settings.BackupOptions {
	return &settings.BackupOptions{ID: "11111111-2222-3333-4444-555555555555", Namespace: "n", Template: "custom"}
}

// The free app holds two saved jobs; the third is the paywall, and only the first two run when unpaid.
func TestThirdJobIsPaidAndOnlyTwoRun(t *testing.T) {
	d, priv := freeDaemon(t)
	_, err := d.store.Update(func(s *settings.Settings) error {
		s.Prefs.FreeTierSeen = true
		for _, id := range []string{"a", "b"} {
			s.Jobs = append(s.Jobs, settings.Job{ID: id, Name: id, Kind: settings.KindCopy, Source: "gdrive:x", Dest: "/tmp/" + id})
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	code, b := post(d.createJob, `{"name":"c","kind":"copy","source":"gdrive:x","dest":"/tmp/c"}`)
	if code != 402 || b["feature"] != "sync" {
		t.Fatalf("third job: %d %v", code, b)
	}
	_, _ = d.store.Update(func(s *settings.Settings) error {
		s.Jobs = append(s.Jobs, settings.Job{ID: "c", Name: "c", Kind: settings.KindCopy, Source: "gdrive:x", Dest: "/tmp/c"})
		return nil
	}) // a third job from a lapsed licence
	if err := d.jobAllowed(settings.Job{ID: "b", Source: "gdrive:x", Dest: "/tmp/b"}, "manual"); err != nil {
		t.Fatalf("second job runs: %v", err)
	}
	if err := d.jobAllowed(settings.Job{ID: "c", Source: "gdrive:x", Dest: "/tmp/c"}, "manual"); err == nil {
		t.Fatal("the third job does not run unpaid")
	}
	grant(t, d, priv, license.FeatureAll)
	if err := d.jobAllowed(settings.Job{ID: "c", Source: "gdrive:x", Dest: "/tmp/c"}, "manual"); err != nil {
		t.Fatalf("paid third job: %v", err)
	}
}

// A saved job runs by hand once a day when unpaid; paid and kept jobs are not limited.
func TestManualRunOncePerDayUnpaid(t *testing.T) {
	d, priv := freeDaemon(t)
	clock := time.Date(2026, 12, 14, 9, 0, 0, 0, time.UTC)
	old := now
	now = func() time.Time { return clock }
	t.Cleanup(func() { now = old })
	last := map[string]time.Time{}
	d.lastRunFn = func(id string) time.Time { return last[id] }
	_, _ = d.store.Update(func(s *settings.Settings) error {
		s.Prefs.FreeTierSeen, s.Prefs.Kept = true, []string{"old"}
		return nil
	})
	j := settings.Job{ID: "a", Source: "gdrive:x", Dest: "/tmp/a"}
	if err := d.jobAllowed(j, "manual"); err != nil {
		t.Fatalf("first run: %v", err)
	}
	last["a"] = clock
	clock = clock.Add(2 * time.Hour)
	var pw paywallError
	if err := d.jobAllowed(j, "manual"); !errors.As(err, &pw) || pw.v.Feature != license.FeatureAutomation {
		t.Fatalf("second run within a day: %v", err)
	}
	clock = clock.Add(23 * time.Hour)
	if err := d.jobAllowed(j, "manual"); err != nil {
		t.Fatalf("a day later: %v", err)
	}
	last["old"] = clock
	if err := d.jobAllowed(settings.Job{ID: "old", Source: "gdrive:x", Dest: "/tmp/o"}, "manual"); err != nil {
		t.Fatalf("a kept job is not limited: %v", err)
	}
	last["a"] = clock
	grant(t, d, priv, license.FeatureAll)
	if err := d.jobAllowed(j, "manual"); err != nil {
		t.Fatalf("paid: %v", err)
	}
}

// A subscription that is not renewed: one account is picked (the first, unless chosen),
// the others are hidden and remembered, the banner data says so, and renewing brings them back.
func TestLapsedSubscriberHidesOtherAccounts(t *testing.T) {
	d, priv := freeDaemon(t)
	_, _ = d.store.Update(func(s *settings.Settings) error {
		s.Mounts = []settings.Mount{{ID: "g", Name: "g", Remote: "gdrive:"}, {ID: "d", Name: "d", Remote: "dbx:"}, {ID: "c", Name: "c", Remote: "secret:"}}
		s.Prefs.FreeTierSeen = true
		return nil
	})
	grant(t, d, priv, license.FeatureAll)
	d.reconcileTier()
	if !d.store.Get().Prefs.WasPaid || d.lapsed() {
		t.Fatal("while paid: remembered, not lapsed")
	}
	if doc := d.licenseDoc(); doc.Lapsed || len(doc.Hidden) != 0 {
		t.Fatalf("paid doc: %+v", doc)
	}
	if d.hideMount(settings.Mount{ID: "d", Remote: "dbx:"}) {
		t.Fatal("nothing hidden while paid")
	}
	_ = d.lic.Remove() // the subscription ends
	doc := d.licenseDoc()
	if !doc.Lapsed || doc.FreeRemote == "" {
		t.Fatalf("lapsed doc: %+v", doc)
	}
	pin := d.store.Get().Prefs
	if pin.FreeRemote == "" || !pin.FreeRemoteSince.IsZero() {
		t.Fatalf("a first account is picked without starting the one-day wait: %+v", pin)
	}
	if doc.FreeChangeAt != nil {
		t.Fatal("the person may choose another account right away")
	}
	// whichever account was picked, the other real account is hidden and its crypt layer too
	other := map[string]string{"gdrive": "dbx:", "dbx": "gdrive:"}[pin.FreeRemote]
	if !d.hideMount(settings.Mount{ID: "x", Remote: other}) || d.hideMount(settings.Mount{ID: "x", Remote: pin.FreeRemote + ":"}) {
		t.Fatalf("hiding wrong for pin %q", pin.FreeRemote)
	}
	if len(doc.Hidden) == 0 {
		t.Fatal("banner needs the hidden names")
	}
	// choosing one is allowed at once and swaps what is hidden
	rec := httptest.NewRecorder()
	d.putFreeRemote(rec, httptest.NewRequest("PUT", "/api/free-remote", strings.NewReader(`{"name":"dbx"}`)))
	if rec.Code != 200 || d.store.Get().Prefs.FreeRemote != "dbx" {
		t.Fatalf("choose: %d %s", rec.Code, rec.Body)
	}
	if !d.hideMount(settings.Mount{ID: "x", Remote: "secret:"}) || d.hideMount(settings.Mount{ID: "x", Remote: "dbx:"}) {
		t.Fatal("hiding did not follow the choice")
	}
	grant(t, d, priv, license.FeatureAll) // renewed
	if d.hideMount(settings.Mount{ID: "x", Remote: "secret:"}) || d.licenseDoc().Lapsed {
		t.Fatal("renewing brings everything back")
	}
}
