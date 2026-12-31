package daemon

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
)

// workerStub answers the Licensing routes the daemon calls, signing real
// licences with the test key so the daemon's offline verification is exercised.
func workerStub(t *testing.T, priv ed25519.PrivateKey, paid *bool, limit *bool) *httptest.Server {
	mint := func(id string, ttl time.Duration) string {
		tok, err := license.Sign(priv, license.Claims{ID: id, Features: []license.Feature{license.FeatureAll}, Account: "acct_1", Expires: time.Now().Add(ttl).Unix()})
		if err != nil {
			t.Fatal(err)
		}
		return tok
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var in map[string]string
		_ = json.NewDecoder(r.Body).Decode(&in)
		reply := func(code int, v any) { w.WriteHeader(code); _ = json.NewEncoder(w).Encode(v) }
		switch r.URL.Path {
		case "/v1/checkout":
			reply(200, map[string]string{"url": "https://pay.example/cs_1", "session_id": "cs_1"})
		case "/v1/claim":
			switch {
			case in["code"] == "ABCD-2345" && *limit:
				reply(409, map[string]string{"error": "install_limit"})
			case in["code"] == "ABCD-2345":
				reply(200, map[string]any{"licence": mint("lic_code", 14*24*time.Hour), "install_id": in["install_id"]})
			case in["code"] != "":
				reply(404, map[string]string{"error": "invalid_code"})
			case !*paid:
				reply(202, map[string]string{"status": "pending"})
			case len(in["install_id"]) < 8:
				reply(400, map[string]string{"error": "install_id_required"})
			default:
				reply(200, map[string]any{"licence": mint("lic_paid", 14*24*time.Hour)})
			}
		case "/v1/plans/enterspace-light":
			reply(200, map[string]any{"plans": []map[string]any{
				{"plan": "monthly", "kind": "subscription", "interval": "month", "free_trial_days": nil},
				{"plan": "yearly", "kind": "subscription", "interval": "year", "free_trial_days": 7, "price_cents": 4999, "currency": "usd"},
				{"plan": "lifetime-owner", "kind": "one-time", "free_trial_days": nil},
			}})
		case "/v1/licence/refresh":
			reply(200, map[string]any{"licence": mint("lic_fresh", 14*24*time.Hour)})
		case "/v1/installs":
			reply(200, license.Installs{Installs: []license.Install{{InstallID: "x", App: license.App}}, Used: 1, Limit: 10})
		case "/v1/unlink":
			reply(200, map[string]bool{"ok": true})
		default:
			if strings.HasPrefix(r.URL.Path, "/v1/revocations/") {
				doc, _ := license.SignRevocations(priv, license.Revocations{Issued: time.Now().Unix(), IDs: []string{}})
				_, _ = w.Write([]byte(doc))
				return
			}
			reply(404, nil)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestPurchaseAndLifetimeClaimRoutes(t *testing.T) {
	p := newPacksRig(t)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/license", p.d.getLicense)
	mux.HandleFunc("GET /api/license/plans", p.d.getPlans)
	mux.HandleFunc("POST /api/license/checkout", p.d.postCheckout)
	mux.HandleFunc("POST /api/license/claim", p.d.postClaim)
	mux.HandleFunc("POST /api/license/redeem", p.d.postRedeem)
	mux.HandleFunc("GET /api/license/installs", p.d.getInstalls)
	mux.HandleFunc("POST /api/license/unlink", p.d.postUnlink)
	do := func(method, url, body string) *httptest.ResponseRecorder {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(method, url, strings.NewReader(body)))
		return rec
	}

	paid, limit := false, false
	srv := workerStub(t, p.priv, &paid, &limit)
	t.Setenv("ESL_LICENSING_URL", srv.URL)
	// Shipped as "live" with no override, purchases are on (and the buttons point at the live service, not the stub).
	t.Setenv("ESL_LICENSING_URL", "")
	var shipped struct {
		Purchases bool
		Env       string
	}
	_ = json.Unmarshal(do("GET", "/api/license", "").Body.Bytes(), &shipped)
	if !shipped.Purchases || shipped.Env != "live" {
		t.Errorf("a shipped build must offer purchases against the live service: %+v", shipped)
	}
	t.Setenv("ESL_LICENSING_URL", srv.URL)
	// With the developer override, purchases are on.
	var doc struct {
		Purchases bool
		Env       string
	}
	_ = json.Unmarshal(do("GET", "/api/license", "").Body.Bytes(), &doc)
	if !doc.Purchases || doc.Env != "live" {
		t.Errorf("purchases %v env %q", doc.Purchases, doc.Env)
	}

	for _, bad := range []string{"bogus", "all", "theater"} {
		if rec := do("POST", "/api/license/checkout", `{"plan":"`+bad+`"}`); rec.Code != 400 {
			t.Errorf("plan %q must not be purchasable from the app: %d", bad, rec.Code)
		}
	}
	// The trial comes from the service.
	rec := do("GET", "/api/license/plans", "")
	var offered []struct {
		Plan          string
		FreeTrialDays int `json:"free_trial_days"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &offered)
	if rec.Code != 200 || len(offered) != 3 || offered[0].Plan != "monthly" || offered[0].FreeTrialDays != 0 || offered[1].Plan != "yearly" || offered[1].FreeTrialDays != 7 || offered[2].Plan != "lifetime-owner" {
		t.Fatalf("plans: %d %s", rec.Code, rec.Body)
	}
	if rec := do("POST", "/api/license/checkout", `{"plan":"lifetime-owner"}`); rec.Code != 200 {
		t.Errorf("the one-time Lifetime plan can be bought: %d %s", rec.Code, rec.Body)
	}
	rec = do("POST", "/api/license/checkout", `{"plan":"yearly"}`)
	var co struct{ URL, SessionID string }
	_ = json.Unmarshal(rec.Body.Bytes(), &co)
	if rec.Code != 200 || co.SessionID != "cs_1" || !strings.HasPrefix(co.URL, "https://") {
		t.Fatalf("checkout: %d %s", rec.Code, rec.Body)
	}
	if rec := do("POST", "/api/license/claim", `{"sessionId":"cs_1"}`); rec.Code != 202 || p.d.lic.Has(license.FeatureTheater) {
		t.Fatalf("pending: %d", rec.Code)
	}
	paid = true
	if rec := do("POST", "/api/license/claim", `{"sessionId":"cs_1"}`); rec.Code != 200 || !p.d.lic.Has(license.FeatureTheater) {
		t.Fatalf("paid claim: %d %s", rec.Code, rec.Body)
	}

	// Lifetime code from the Mac/iOS app.
	_ = p.d.lic.Remove()
	if rec := do("POST", "/api/license/redeem", `{"code":"ZZZZ-9999"}`); rec.Code != 404 || !strings.Contains(rec.Body.String(), "not valid") {
		t.Fatalf("bad code: %d %s", rec.Code, rec.Body)
	}
	limit = true
	if rec := do("POST", "/api/license/redeem", `{"code":"abcd-2345"}`); rec.Code != 409 || !strings.Contains(rec.Body.String(), "10 computers") {
		t.Fatalf("install limit: %d %s", rec.Code, rec.Body)
	}
	limit = false
	if rec := do("POST", "/api/license/redeem", `{"code":"abcd-2345"}`); rec.Code != 200 || !p.d.lic.Has(license.FeatureInspector) {
		t.Fatalf("redeem: %d %s", rec.Code, rec.Body)
	}
	if id := p.d.installID(); len(id) < 16 || id != p.d.installID() {
		t.Errorf("install id not stable: %q", id)
	}
	if rec := do("GET", "/api/license/installs", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), `"limit": 10`) {
		t.Errorf("installs: %d %s", rec.Code, rec.Body)
	}
	// Freeing this machine forgets the licence.
	if rec := do("POST", "/api/license/unlink", `{"installId":"`+p.d.installID()+`"}`); rec.Code != 200 || p.d.lic.Has(license.FeatureInspector) {
		t.Errorf("unlink self: %d", rec.Code)
	}

	// Background refresh swaps a licence that is near expiry and never locks on failure.
	near, _ := license.Sign(p.priv, license.Claims{ID: "lic_near", Features: []license.Feature{license.FeatureAll}, Account: "acct_1", Expires: time.Now().Add(24 * time.Hour).Unix()})
	if err := p.d.lic.Activate(near); err != nil || !p.d.lic.DueForRefresh() {
		t.Fatal(err)
	}
	if err := p.d.refreshLicence(context.Background()); err != nil || p.d.lic.DueForRefresh() || p.d.lic.Status().ID != "lic_fresh" {
		t.Fatalf("refresh: %v %+v", err, p.d.lic.Status())
	}
	srv.Close()
	near2, _ := license.Sign(p.priv, license.Claims{ID: "lic_near2", Features: []license.Feature{license.FeatureAll}, Account: "acct_1", Expires: time.Now().Add(24 * time.Hour).Unix()})
	_ = p.d.lic.Activate(near2)
	if err := p.d.refreshLicence(context.Background()); err == nil || !p.d.lic.Has(license.FeatureAll) {
		t.Fatalf("an unreachable service must report but never lock: %v", err)
	}
}
