package daemon

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
)

// till answers the service's routes: a session id says what became of it
// ("cs_paid…", "cs_gone…", anything else is still unpaid).
type till struct {
	srv   *httptest.Server
	asked []string
	exp   int64 // what a claimed licence expires at
	down  bool
}

func newTill(t *testing.T, priv ed25519.PrivateKey) *till {
	s := &till{exp: time.Now().Add(14 * 24 * time.Hour).Unix()}
	mint := func(id string) string {
		tok, err := license.Sign(priv, license.Claims{ID: id, Features: []license.Feature{license.FeatureAll}, Account: "acct_1", Expires: s.exp})
		if err != nil {
			t.Error(err)
		}
		return tok
	}
	s.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var in map[string]string
		_ = json.NewDecoder(r.Body).Decode(&in)
		reply := func(code int, v any) { w.WriteHeader(code); _ = json.NewEncoder(w).Encode(v) }
		s.asked = append(s.asked, strings.TrimPrefix(r.URL.Path, "/v1/")+" "+in["session_id"])
		switch id := in["session_id"]; {
		case s.down:
			reply(503, map[string]string{"error": "maintenance"})
		case r.URL.Path == "/v1/checkout":
			reply(200, map[string]string{"url": "https://pay.example/x", "session_id": "cs_new"})
		case r.URL.Path == "/v1/licence/refresh":
			reply(200, map[string]string{"licence": mint("lic_fresh")})
		case r.URL.Path != "/v1/claim":
			reply(404, nil)
		case strings.HasPrefix(id, "cs_paid"):
			reply(200, map[string]string{"licence": mint("lic_" + id)})
		case strings.HasPrefix(id, "cs_gone"):
			reply(404, map[string]string{"error": "unknown_session"})
		default:
			reply(202, map[string]string{"status": "pending"})
		}
	}))
	t.Cleanup(s.srv.Close)
	t.Setenv("ESL_LICENSING_URL", s.srv.URL)
	return s
}

func (s *till) take() string { a := strings.Join(s.asked, ","); s.asked = nil; return a }

func ids(d *Daemon) string {
	var out []string
	for id := range d.checkouts() {
		out = append(out, id)
	}
	sort.Strings(out)
	return strings.Join(out, ",")
}

// at sets the daemon's clock for the rest of the test.
func at(t *testing.T, when time.Time) {
	t.Helper()
	old := now
	now = func() time.Time { return when }
	t.Cleanup(func() { now = old })
}

func TestALicencePastItsGraceIsRefreshed(t *testing.T) {
	d, priv := licenseDaemon(t)
	s := newTill(t, priv)
	// A computer that was off for weeks: the licence on disk ended 16 days ago.
	old, _ := license.Sign(priv, license.Claims{ID: "lic_old", Features: []license.Feature{license.FeatureAll}, Account: "acct_1", Expires: time.Now().Add(-16 * 24 * time.Hour).Unix()})
	if err := os.WriteFile(filepath.Join(d.lic.Dir(), "license.key"), []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	d.lic = license.New(d.lic.Dir(), []ed25519.PublicKey{priv.Public().(ed25519.PublicKey)})
	if d.lic.Has(license.FeatureAll) {
		t.Fatal("it is past its grace")
	}
	// The service can't be reached at first; it is asked again soon, not six hours later.
	var times licenceTimes
	start := time.Now()
	s.down = true
	if err := d.licencePass(context.Background(), &times); err == nil || !times.retry {
		t.Fatalf("a failed pass is reported and retried: %v", err)
	}
	s.down = false
	at(t, start.Add(5*time.Minute))
	s.take()
	if _ = d.licencePass(context.Background(), &times); s.take() != "" {
		t.Error("not before the retry is due")
	}
	at(t, start.Add(16*time.Minute))
	_ = d.licencePass(context.Background(), &times)
	if !d.lic.Has(license.FeatureAll) || d.lic.Status().ID != "lic_fresh" {
		t.Fatalf("after the refresh: %+v", d.lic.Status())
	}
	s.take()
	at(t, start.Add(2*time.Hour))
	if _ = d.licencePass(context.Background(), &times); s.take() != "" {
		t.Error("a working service is asked every six hours")
	}
}

// A purchase that was paid after its window closed is installed when Buy is pressed
// again; no second checkout is opened for it.
func TestBuyPicksUpAPurchasePaidMeanwhile(t *testing.T) {
	d, priv := licenseDaemon(t)
	s := newTill(t, priv)
	if rec := call(d.postCheckout, "POST", `{"plan":"yearly"}`); rec.Code != 200 || ids(d) != "cs_new" {
		t.Fatalf("a started purchase is on the list: %d %q", rec.Code, ids(d))
	}
	d.noteCheckout("cs_gone", "yearly")
	if rec := call(d.postCheckout, "POST", `{"plan":"yearly"}`); rec.Code != 200 || !strings.Contains(rec.Body.String(), "pay.example") {
		t.Fatalf("nothing paid yet: the checkout opens: %d %s", rec.Code, rec.Body)
	}
	d.noteCheckout("cs_paid", "yearly")
	d.uiClaimed.Store(now().Unix()) // the window stopped asking a moment ago
	s.take()
	rec := call(d.postCheckout, "POST", `{"plan":"yearly"}`)
	if rec.Code != 200 || !strings.Contains(rec.Body.String(), `"licensed": true`) || strings.Contains(s.take(), "checkout") || d.lic.Status().ID != "lic_cs_paid" {
		t.Errorf("buy with a paid purchase waiting: %d %s", rec.Code, rec.Body)
	}
	if strings.Contains(ids(d), "cs_paid") {
		t.Errorf("still on the list: %q", ids(d))
	}
}

func TestAPurchaseIsKeptUntilItsLicenceIsStored(t *testing.T) {
	d, priv := licenseDaemon(t)
	s := newTill(t, priv)
	c, _, err := d.licensingClient()
	if err != nil {
		t.Fatal(err)
	}
	d.noteCheckout("cs_paid", "yearly")
	at(t, time.Now().Add(72*time.Hour)) // no longer a recent one
	s.down = true
	if got, soon := d.claimCheckouts(context.Background(), c); got || !soon || ids(d) != "cs_paid" {
		t.Fatalf("service down: asked again soon: %v %v %q", got, soon, ids(d))
	}
	s.down, s.exp = false, time.Now().Add(-90*24*time.Hour).Unix() // a licence this computer can't accept
	if got, _ := d.claimCheckouts(context.Background(), c); got || ids(d) != "cs_paid" {
		t.Fatalf("not installed: %v %q", got, ids(d))
	}
	// A licence that never ends is not traded for a claimed one.
	s.exp = time.Now().Add(14 * 24 * time.Hour).Unix()
	life, _ := license.Sign(priv, license.Claims{ID: "life", Features: []license.Feature{license.FeatureAll}, Account: "acct_2"})
	_ = d.lic.Activate(life)
	s.take()
	if got, soon := d.claimCheckouts(context.Background(), c); got || soon || s.take() != "" || d.lic.Status().ID != "life" {
		t.Error("a lifetime licence was replaced")
	}
}

func TestACheckoutIdWorksInTheKeyField(t *testing.T) {
	d, priv := licenseDaemon(t)
	newTill(t, priv)
	if rec := call(d.putLicense, "PUT", `{"key":" cs_gone "}`); rec.Code != 404 || ids(d) != "" {
		t.Errorf("an unknown one: %d %q", rec.Code, ids(d))
	}
	if rec := call(d.putLicense, "PUT", `{"key":"cs_open"}`); rec.Code != 202 || ids(d) != "cs_open" {
		t.Errorf("not paid yet: %d %q", rec.Code, ids(d))
	}
	// One that was started here keeps its plan and its date.
	d.noteCheckout("cs_mine", "yearly")
	if rec := call(d.putLicense, "PUT", `{"key":"cs_mine"}`); rec.Code != 202 || d.checkouts()["cs_mine"].Plan != "yearly" {
		t.Errorf("a known one: %d %+v", rec.Code, d.checkouts())
	}
	if rec := call(d.putLicense, "PUT", `{"key":"cs_paid"}`); rec.Code != 200 || !d.lic.Has(license.FeatureAll) {
		t.Errorf("paid: %d", rec.Code)
	}
}
