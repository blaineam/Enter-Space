package daemon

import (
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/blaineam/enter-space-light/internal/entitle"
	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/settings"
	"github.com/rclone/rclone/fs/config"
)

// rcloneConf reads the loaded rclone.conf for the entitle rules.
type rcloneConf struct{}

func (rcloneConf) Type(name string) (string, bool) {
	d := config.LoadedData()
	if !d.HasSection(name) {
		return "", false
	}
	t, _ := d.GetValue(name, "type")
	return t, true
}

func (rcloneConf) Get(name, key string) string {
	v, _ := config.LoadedData().GetValue(name, key)
	return v
}

func (rcloneConf) Names() []string { return config.LoadedData().GetSectionList() }

// paid reports whether the installed licence grants f.
func (d *Daemon) paid(f license.Feature) bool { return d.lic.Has(f) }

// gateError carries a refusal out of a settings update so the handler can
// answer 402 with what to buy.
type gateError struct{ v entitle.Verdict }

func (g gateError) Error() string { return g.v.Reason }

// now is the clock; tests replace it.
var now = time.Now

func pinOf(s settings.Settings) entitle.Pin {
	return entitle.Pin{Name: s.Prefs.FreeRemote, Since: s.Prefs.FreeRemoteSince}
}

// freeVerdict judges the storage accounts a set of paths uses against the
// current free pin.
func (d *Daemon) freeVerdict(s settings.Settings, specs ...string) entitle.Verdict {
	var roots []string
	for _, sp := range specs {
		roots = append(roots, entitle.Roots(sp, rcloneConf{})...)
	}
	free := entitle.Effective(pinOf(s), rcloneConf{}, now())
	return entitle.Remotes(free, unique(roots), d.paid(license.FeatureRemotes))
}

func unique(in []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range in {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out
}

// claimInto applies a free verdict inside a settings update: it refuses with
// a gateError or pins the free account.
func (d *Daemon) claimInto(s *settings.Settings, specs ...string) error {
	v := d.freeVerdict(*s, specs...)
	if !v.OK {
		return gateError{v}
	}
	if v.Claim != "" {
		s.Prefs.FreeRemote, s.Prefs.FreeRemoteSince = v.Claim, now()
	}
	return nil
}

// rootsOf is every storage account a set of paths uses.
func rootsOf(specs ...string) []string {
	var r []string
	for _, sp := range specs {
		r = append(r, entitle.Roots(sp, rcloneConf{})...)
	}
	return unique(r)
}

// keptEdit judges an edit to a drive or job that existed before the free tier.
func keptEdit(oldSpecs, newSpecs []string, oldAuto, newAuto bool) error {
	if !entitle.KeptEditOK(rootsOf(oldSpecs...), rootsOf(newSpecs...), oldAuto, newAuto) {
		return gateError{entitle.Verdict{Feature: license.FeatureRemotes,
			Reason: "This was set up before the free tier and keeps working as it is. Pointing it at another storage account or making it run by itself is a paid feature."}}
	}
	return nil
}

// writePaywall answers 402 with the feature to buy and the plain reason. The
// Google Play build has no purchase at all, so it names no store and no link.
func writePaywall(w http.ResponseWriter, v entitle.Verdict) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusPaymentRequired)
	body := map[string]any{"error": v.Reason, "feature": v.Feature, "paywall": true}
	if license.NoPurchases() {
		body["store"] = "play"
	} else {
		body["buyUrl"] = license.BuyURL
	}
	writeJSONBody(w, body)
}

// jobAllowed is the runner's gate. A job that existed before the free tier
// keeps running. Otherwise a manual run is free; a run started by a schedule,
// at start or by a drive is paid automation; and the accounts it touches must
// be covered by the free account (the limit applies to manual runs too).
func (d *Daemon) jobAllowed(j settings.Job, reason string) error {
	doc := d.store.Get()
	if doc.Prefs.IsKept(j.ID) {
		return nil
	}
	// Unpaid, only the first two saved jobs run (a lapsed licence with more).
	if !d.paid(license.FeatureSync) {
		for i, x := range doc.Jobs {
			if x.ID == j.ID && i >= entitle.FreeJobLimit {
				return jobsNE(entitle.MoreJobs(i, d.paid))
			}
		}
	}
	if reason == "manual" {
		if v, _ := entitle.ManualRun(d.lastRun(j.ID), now(), d.paid); !v.OK {
			return jobsNE(v)
		}
	}
	judged := settings.Job{ID: j.ID, Backup: j.Backup, Triggers: manualTriggers(j.Triggers, reason)}
	if reason != "manual" {
		judged.Triggers = j.Triggers
		if !entitle.IsAutomation(judged.Triggers) {
			judged.Triggers.Every = "auto" // started by a trigger: automation by definition
		}
	}
	if v := entitle.Job(judged, d.paid); !v.OK {
		return jobsNE(v)
	}
	if fv := d.freeVerdict(doc, j.Source, j.Dest); !fv.OK {
		return jobsNE(fv)
	}
	return nil
}

// manualTriggers keeps the job's automatic triggers only when the run was
// started by one of them; "manual" runs are judged as manual.
func manualTriggers(t settings.Triggers, reason string) settings.Triggers {
	if reason == "manual" {
		return settings.Triggers{}
	}
	return t
}

// lapsed is true when a paid licence was seen before and is not in force now.
func (d *Daemon) lapsed() bool {
	return d.store.Get().Prefs.WasPaid && !d.paid(license.FeatureRemotes)
}

// reconcileTier keeps the lapsed-subscriber state right. It is idempotent and
// cheap. While paid it remembers that fact; once lapsed with no free account
// chosen it picks the first configured account (without starting the one-day
// wait, so the person can still choose another right away).
func (d *Daemon) reconcileTier() {
	paid := d.paid(license.FeatureRemotes)
	doc := d.store.Get()
	switch {
	case paid && !doc.Prefs.WasPaid:
		_, _ = d.store.Update(func(s *settings.Settings) error { s.Prefs.WasPaid = true; return nil })
	case !paid && doc.Prefs.WasPaid && entitle.Effective(pinOf(doc), rcloneConf{}, now()) == "":
		if first := entitle.FirstAccount(rcloneConf{}); first != "" {
			_, _ = d.store.Update(func(s *settings.Settings) error {
				s.Prefs.FreeRemote, s.Prefs.FreeRemoteSince = first, time.Time{}
				return nil
			})
		}
	}
}

// hiddenRemotes names the configured remotes a lapsed subscriber cannot use.
func (d *Daemon) hiddenRemotes() map[string]bool {
	if !d.lapsed() {
		return nil
	}
	doc := d.store.Get()
	return entitle.Hidden(rcloneConf{}, entitle.Effective(pinOf(doc), rcloneConf{}, now()))
}

// hideMount is the mounts manager's Hide hook: a lapsed subscriber's drives
// on other accounts stay disconnected and out of sight. Kept drives (set up
// before the free tier) are never hidden.
func (d *Daemon) hideMount(m settings.Mount) bool {
	if d.store.Get().Prefs.IsKept(m.ID) {
		return false
	}
	h := d.hiddenRemotes()
	return len(h) > 0 && h[entitle.SplitName(m.Remote)]
}

// configGate refuses configuring a second storage account in the free app.
// Wrappers (crypt, alias…) are judged by the account they sit on.
func (d *Daemon) configGate(typ string, params map[string]string) entitle.Verdict {
	ok := entitle.Verdict{OK: true}
	if d.paid(license.FeatureRemotes) {
		return ok
	}
	doc := d.store.Get()
	switch typ {
	case "crypt", "alias", "chunker", "compress", "hasher", "cache":
		return d.freeVerdict(doc, params["remote"])
	case "union", "combine":
		var specs []string
		for _, u := range strings.Fields(params["upstreams"]) {
			if i := strings.Index(u, "="); i >= 0 && typ == "combine" {
				u = u[i+1:]
			}
			specs = append(specs, u)
		}
		return d.freeVerdict(doc, specs...)
	case "local":
		return ok
	}
	if len(entitle.Accounts(rcloneConf{})) >= 1 {
		return entitle.Verdict{Feature: license.FeatureRemotes, Reason: "The free app works with one storage account. Another account is a paid feature."}
	}
	return ok
}

func jobsNE(v entitle.Verdict) error { return paywallError{v} }

// paywallError is what jobs refuse with; runJob turns it into a 402.
type paywallError struct{ v entitle.Verdict }

func (p paywallError) Error() string { return p.v.Reason }

// keepExisting runs once when the first free-tier version starts: drives and
// jobs that already exist keep working exactly as they are.
func (d *Daemon) keepExisting() {
	_, _ = d.store.Update(func(s *settings.Settings) error { s.KeepExisting(); return nil })
}

// putFreeRemote changes the free storage account, at most once a day.
func (d *Daemon) putFreeRemote(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name string `json:"name"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	name := strings.TrimSuffix(strings.TrimSpace(body.Name), ":")
	if roots := entitle.Roots(name+":", rcloneConf{}); len(roots) != 1 {
		httpErr(w, http.StatusBadRequest, "choose a storage account (not a folder or a union of several)")
		return
	} else {
		name = roots[0] // an encrypted layer means the account under it
	}
	var next time.Time
	_, err := d.store.Update(func(s *settings.Settings) error {
		p, err := entitle.Repin(pinOf(*s), name, now())
		if err != nil {
			next = entitle.NextChange(pinOf(*s), now())
			return err
		}
		s.Prefs.FreeRemote, s.Prefs.FreeRemoteSince = p.Name, p.Since
		return nil
	})
	if errors.Is(err, entitle.ErrTooSoon) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusTooManyRequests)
		writeJSONBody(w, map[string]any{"error": err.Error(), "retryAt": next})
		return
	}
	if err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	if d.mounts != nil {
		d.mounts.Kick() // drives re-evaluate which are read-only
	}
	d.hub.notify()
	writeJSON(w, d.licenseDoc())
}

// lastRun is when the job last started (zero if never).
func (d *Daemon) lastRun(id string) time.Time {
	if d.lastRunFn != nil {
		return d.lastRunFn(id)
	}
	if d.runner == nil {
		return time.Time{}
	}
	return d.runner.LastStart(id)
}
