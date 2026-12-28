package daemon

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
	"github.com/blaineam/enter-space/go/internal/settings"
)

// Nothing the Google Play edition says may hint that something can be bought.
var buyingWords = regexp.MustCompile(`(?i)\b(paid|pay|payment|buy|purchase\w*|subscri\w+|premium|upgrade\w*|unlock\w*|packs?|plans?|licen[cs]e\w*|lifetime|trial|free|pro)\b|https?:`)

func playEdition(t *testing.T) {
	t.Helper()
	old := license.Distribution
	license.Distribution = "play"
	t.Cleanup(func() { license.Distribution = old })
}

// Every limit is still enforced in the Play edition, and says so in one plain
// line. The same requests in the direct edition keep their own words.
func TestPlayLimitsAreEnforcedInPlainWords(t *testing.T) {
	for _, edition := range []string{"play", "direct"} {
		t.Run(edition, func(t *testing.T) {
			d, _ := freeDaemon(t)
			if edition == "play" {
				playEdition(t)
			}
			_, _ = d.store.Update(func(s *settings.Settings) error {
				s.Prefs.FreeRemote, s.Prefs.FreeRemoteSince, s.Prefs.FreeTierSeen = "gdrive", now(), true
				s.Prefs.Kept = []string{"old"}
				for _, id := range []string{"old", "a"} {
					s.Jobs = append(s.Jobs, settings.Job{ID: id, Name: id, Kind: settings.KindCopy, Source: "gdrive:x", Dest: "/tmp/" + id})
				}
				return nil
			})
			d.lastRunFn = func(string) time.Time { return now() }
			said := map[string]string{}
			req := func(name string, h http.HandlerFunc, method, id, body string, want int) {
				t.Helper()
				r := httptest.NewRequest(method, "/x", strings.NewReader(body))
				r.SetPathValue("id", id)
				rec := httptest.NewRecorder()
				h(rec, r)
				var b struct{ Error, Store, BuyURL string }
				_ = json.Unmarshal(rec.Body.Bytes(), &b)
				if rec.Code != want || b.Error == "" {
					t.Errorf("%s: %d %s", name, rec.Code, rec.Body)
				}
				if want == 402 && (b.Store == "play") != (edition == "play") {
					t.Errorf("%s: store %q", name, b.Store)
				}
				if edition == "play" && b.BuyURL != "" {
					t.Errorf("%s: the Play edition gave a link", name)
				}
				said[name] = b.Error
			}
			job := func(extra string) string {
				return `{"name":"j","kind":"copy","source":"gdrive:a","dest":"/tmp/x"` + extra + `}`
			}
			req("second account", d.createMount, "POST", "", `{"name":"x","remote":"dbx:"}`, 402)
			req("third sync", d.createJob, "POST", "", job(""), 402)
			req("schedule", d.createJob, "POST", "", job(`,"triggers":{"every":"6h"}`), 402)
			req("schedule on edit", d.updateJob, "PUT", "a", job(`,"triggers":{"daily":"02:00"}`), 402)
			req("backup", d.createJob, "POST", "", job(`,"backup":{"id":"11111111-2222-3333-4444-555555555555","namespace":"n","template":"custom","retentionDays":30}`), 402)
			req("kept item widened", d.updateJob, "PUT", "old", strings.Replace(job(""), "gdrive:a", "dbx:", 1), 402)
			req("link on another account", d.postLink, "POST", "", `{"fs":"dbx:","path":"a"}`, 402)
			req("switch too soon", d.putFreeRemote, "PUT", "", `{"name":"dbx"}`, 429)
			req("tool route", d.requires(license.FeatureDoppel, func(http.ResponseWriter, *http.Request) { t.Error("ran without the feature") }), "POST", "", `{}`, 402)
			said["new account"] = d.configGate("dropbox", nil).Reason
			said["two accounts at once"] = d.configGate("union", map[string]string{"upstreams": "gdrive: dbx:"}).Reason
			for name, run := range map[string]string{"second run in a day": "manual", "scheduled run": "schedule"} {
				err := d.jobAllowed(settings.Job{ID: "a", Source: "gdrive:x", Dest: "/tmp/a"}, run)
				var pw paywallError
				if !errors.As(err, &pw) {
					t.Fatalf("%s: %v", name, err)
				}
				said[name] = pw.v.Reason
			}
			for name, s := range said {
				hinting := buyingWords.FindString(s)
				if s == "" || (edition == "play" && hinting != "") {
					t.Errorf("%s says %q (%q)", name, s, hinting)
				}
				if edition == "direct" && name != "switch too soon" && name != "tool route" && !strings.Contains(s, "paid feature") {
					t.Errorf("the direct edition's %s changed: %q", name, s)
				}
			}
		})
	}
}

// A licence stored by the direct edition changes nothing in the Play edition,
// and no purchase route answers or contacts the licensing service.
func TestPlayIgnoresAStoredLicence(t *testing.T) {
	d, priv := freeDaemon(t)
	grant(t, d, priv, license.FeatureAll)
	if !d.paid(license.FeatureRemotes) {
		t.Fatal("the licence should work in the direct edition")
	}
	playEdition(t)
	for _, f := range []license.Feature{license.FeatureRemotes, license.FeatureSync, license.FeatureAutomation, license.FeatureDoppel} {
		if d.paid(f) {
			t.Errorf("%s is unlocked in the Play edition", f)
		}
	}
	if st := d.lic.Status(); st.Licensed || len(st.Features) != 0 || st.Problem != "" {
		t.Errorf("status: %+v", st)
	}
	if _, _, err := d.licensingClient(); !errors.Is(err, license.ErrNotConfigured) {
		t.Errorf("licensing client: %v", err)
	}
	if rec := call(d.getPlans, "GET", ""); rec.Code != 404 {
		t.Errorf("plans answered %d", rec.Code)
	}
}
