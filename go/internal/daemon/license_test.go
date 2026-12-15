package daemon

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
)

func licenseDaemon(t *testing.T) (*Daemon, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return &Daemon{lic: license.New(t.TempDir(), []ed25519.PublicKey{pub}), hub: newHub(time.Millisecond)}, priv
}

func call(h http.HandlerFunc, method, body string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	h(rec, httptest.NewRequest(method, "/api/license", strings.NewReader(body)))
	return rec
}

func TestLicenseEndpointsAndGate(t *testing.T) {
	d, priv := licenseDaemon(t)
	gated := d.requires(license.FeatureTheater, func(w http.ResponseWriter, _ *http.Request) { writeJSON(w, map[string]bool{"ok": true}) })

	// Locked: the free core keeps working, the pack answers 402 with what to buy.
	rec := call(gated, "GET", "")
	if rec.Code != http.StatusPaymentRequired {
		t.Fatalf("locked gate = %d", rec.Code)
	}
	var pay map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &pay)
	if pay["feature"] != "theater" || pay["buyUrl"] == "" {
		t.Fatalf("402 body: %v", pay)
	}

	if rec := call(d.putLicense, "PUT", `{"key":"nope"}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("bad key = %d", rec.Code)
	}
	if rec := call(d.putLicense, "PUT", `{"key":"x","extra":1}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("unknown field = %d", rec.Code)
	}

	tok, err := license.Sign(priv, license.Claims{ID: "o1", Features: []license.Feature{license.FeatureMusic}, Holder: "Ada"})
	if err != nil {
		t.Fatal(err)
	}
	if rec := call(d.putLicense, "PUT", `{"key":"`+tok+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("activate = %d %s", rec.Code, rec.Body)
	}
	// Music is unlocked, Theater is still behind its pack.
	if rec := call(d.requires(license.FeatureMusic, func(w http.ResponseWriter, _ *http.Request) {}), "GET", ""); rec.Code != http.StatusOK {
		t.Fatalf("unlocked gate = %d", rec.Code)
	}
	if rec := call(gated, "GET", ""); rec.Code != http.StatusPaymentRequired {
		t.Fatalf("other pack must stay locked, got %d", rec.Code)
	}

	var doc licenseDoc
	_ = json.Unmarshal(call(d.getLicense, "GET", "").Body.Bytes(), &doc)
	if !doc.Licensed || doc.Holder != "Ada" || len(doc.Features) != 1 || len(doc.Catalog) != len(license.Known) {
		t.Fatalf("doc: %+v", doc)
	}

	if rec := call(d.deleteLicense, "DELETE", ""); rec.Code != http.StatusOK {
		t.Fatalf("remove = %d", rec.Code)
	}
	if rec := call(d.requires(license.FeatureMusic, func(w http.ResponseWriter, _ *http.Request) {}), "GET", ""); rec.Code != http.StatusPaymentRequired {
		t.Fatalf("removed license still unlocks: %d", rec.Code)
	}
}

func TestCatalogCoversEveryKnownFeature(t *testing.T) {
	seen := map[license.Feature]bool{}
	for _, c := range license.Catalog {
		seen[c.Feature] = true
	}
	for _, f := range license.Known {
		if !seen[f] {
			t.Errorf("feature %s has no catalog entry", f)
		}
	}
}
