package daemon

import (
	"crypto/ed25519"
	"github.com/blaineam/enter-space/go/internal/entitle"
	"net/http"
	"sort"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
	"github.com/blaineam/enter-space/go/internal/paths"
)

// licenseKeys are the signing keys the app trusts. A sandboxed run (ESL_HOME,
// used by tests) may add one more through ESL_TEST_LICENSE_PUBKEY so end-to-end
// tests can mint their own keys; a released build cannot.
func licenseKeys() []ed25519.PublicKey {
	keys := license.TrustedKeys()
	// The Licensing service's pinned public keys for the active environment
	// (live in a released build); a licence it issues verifies offline against these.
	if env, err := license.ActiveEnv(); err == nil {
		keys = append(keys, env.Keys()...)
	}
	if paths.Sandboxed() {
		if k, err := license.SandboxKey(); err == nil {
			keys = append(keys, k)
		}
	}
	return keys
}

type licenseDoc struct {
	license.Status
	BuyURL  string         `json:"buyUrl"`
	Catalog []license.Info `json:"catalog"`
	// Purchases is true when the app can start a checkout and redeem Lifetime
	// codes itself; false until the licensing service's signing key is pinned.
	Purchases bool   `json:"purchases"`
	Env       string `json:"env,omitempty"`
	// Play is true in the Google Play build: free tier only, nothing to buy.
	Play bool `json:"play,omitempty"`
	// FreeRemote is the storage account the free allowance is pinned to, and
	// when it may next be changed (omitted when it may be changed now).
	FreeRemote   string     `json:"freeRemote,omitempty"`
	FreeChangeAt *time.Time `json:"freeChangeAt,omitempty"`
	// Lapsed is true when a paid licence ended: one account is usable, the
	// others are remembered but hidden (Hidden names them).
	Lapsed bool     `json:"lapsed,omitempty"`
	Hidden []string `json:"hidden,omitempty"`
	// Trial is the free trial started on this computer, until it ends.
	Trial *trial `json:"trial,omitempty"`
}

func (d *Daemon) licenseDoc() licenseDoc {
	if d.store != nil {
		d.reconcileTier()
	}
	doc := licenseDoc{Status: d.lic.Status(), BuyURL: license.BuyURL, Catalog: license.Catalog}
	if license.NoPurchases() {
		doc.Play, doc.BuyURL, doc.Catalog = true, "", nil
	} else if _, env, err := d.licensingClient(); err == nil {
		doc.Purchases, doc.Env = true, env.Name
		doc.Trial = d.runningTrial()
	}
	if d.store != nil {
		p := pinOf(d.store.Get())
		doc.FreeRemote = entitle.Effective(p, rcloneConf{}, now())
		doc.Lapsed = d.lapsed()
		for n := range d.hiddenRemotes() {
			doc.Hidden = append(doc.Hidden, n)
		}
		sort.Strings(doc.Hidden)
		if t := entitle.NextChange(p, now()); !t.IsZero() {
			doc.FreeChangeAt = &t
		}
	}
	return doc
}

func (d *Daemon) getLicense(w http.ResponseWriter, _ *http.Request) { writeJSON(w, d.licenseDoc()) }

func (d *Daemon) putLicense(w http.ResponseWriter, r *http.Request) {
	if license.NoPurchases() {
		httpErr(w, http.StatusNotFound, "not available in this version")
		return
	}
	var body struct {
		Key string `json:"key"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	if id, ok := checkoutID(body.Key); ok {
		d.claimSession(w, r, id)
		return
	}
	if err := d.lic.Activate(body.Key); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	d.hub.notify()
	writeJSON(w, d.licenseDoc())
}

func (d *Daemon) deleteLicense(w http.ResponseWriter, _ *http.Request) {
	if err := d.lic.Remove(); err != nil {
		httpErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	d.hub.notify()
	writeJSON(w, d.licenseDoc())
}

// requires wraps a handler for a paid feature. Without the unlock it answers
// 402 with what to buy, so the UI can show the pack instead of an error.
func (d *Daemon) requires(f license.Feature, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.lic.Has(f) {
			next(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusPaymentRequired)
		body := map[string]any{"error": "this needs the " + string(f) + " pack", "feature": f}
		if license.NoPurchases() {
			body["error"], body["store"] = "not available in this version", "play"
		} else {
			body["buyUrl"] = license.BuyURL
		}
		writeJSONBody(w, body)
	}
}
