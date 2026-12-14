package daemon

import (
	"net/http"
	"strings"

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

// freeVerdict judges the storage accounts a set of paths uses against the
// current free pin and, when allowed and new, returns the pin to store.
func (d *Daemon) freeVerdict(free string, specs ...string) entitle.Verdict {
	var roots []string
	for _, sp := range specs {
		roots = append(roots, entitle.Roots(sp, rcloneConf{})...)
	}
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
	v := d.freeVerdict(s.Prefs.FreeRemote, specs...)
	if !v.OK {
		return gateError{v}
	}
	if v.Claim != "" {
		s.Prefs.FreeRemote = v.Claim
	}
	return nil
}

// writePaywall answers 402 with the feature to buy and the plain reason.
func writePaywall(w http.ResponseWriter, v entitle.Verdict) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusPaymentRequired)
	writeJSONBody(w, map[string]any{"error": v.Reason, "feature": v.Feature, "buyUrl": license.BuyURL, "paywall": true})
}

// jobAllowed is the runner's gate: saved jobs are paid, and so is anything
// that runs on its own. A manual run needs only the sync feature.
func (d *Daemon) jobAllowed(j settings.Job, reason string) error {
	v := entitle.Job(settings.Job{ID: j.ID, Triggers: manualTriggers(j.Triggers, reason)}, d.paid)
	if !v.OK {
		return jobsNE(v)
	}
	// The remotes a job touches are checked again at run time, so a licence
	// that lapsed cannot keep syncing a second account.
	if fv := d.freeVerdict(d.store.Get().Prefs.FreeRemote, j.Source, j.Dest); !fv.OK {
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

func (d *Daemon) readOnlyMount(m settings.Mount) bool {
	return entitle.MountReadOnly(m, d.store.Get().Prefs.FreeRemote, rcloneConf{}, d.paid(license.FeatureRemotes))
}

// configGate refuses configuring a second storage account in the free app.
// Wrappers (crypt, alias…) are judged by the account they sit on.
func (d *Daemon) configGate(typ string, params map[string]string) entitle.Verdict {
	ok := entitle.Verdict{OK: true}
	if d.paid(license.FeatureRemotes) {
		return ok
	}
	free := d.store.Get().Prefs.FreeRemote
	switch typ {
	case "crypt", "alias", "chunker", "compress", "hasher", "cache":
		return d.freeVerdict(free, params["remote"])
	case "union", "combine":
		var specs []string
		for _, u := range strings.Fields(params["upstreams"]) {
			if i := strings.Index(u, "="); i >= 0 && typ == "combine" {
				u = u[i+1:]
			}
			specs = append(specs, u)
		}
		return d.freeVerdict(free, specs...)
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
