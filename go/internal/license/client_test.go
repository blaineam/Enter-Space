package license

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeWorker is a stand-in for the Licensing service's routes this client uses.
type fakeWorker struct {
	t        *testing.T
	priv     ed25519.PrivateKey
	mu       sync.Mutex
	paid     bool
	installs map[string]bool
	limit    int
	refunded bool
	calls    []string
	now      time.Time
}

func (f *fakeWorker) licence(id string, ttl time.Duration) string {
	tok, err := Sign(f.priv, Claims{ID: id, Features: []Feature{FeatureAll}, Account: "acct_1", Issued: f.now.Unix(), Expires: f.now.Add(ttl).Unix()})
	if err != nil {
		f.t.Fatal(err)
	}
	return tok
}

func (f *fakeWorker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, r.Method+" "+r.URL.Path)
	var in map[string]string
	_ = json.NewDecoder(r.Body).Decode(&in)
	out := func(code int, v any) { w.WriteHeader(code); _ = json.NewEncoder(w).Encode(v) }
	bearer := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	switch r.URL.Path {
	case "/v1/checkout":
		if in["product"] != ServiceProduct || in["plan"] == "" {
			out(400, map[string]string{"error": "bad_request"})
			return
		}
		out(200, map[string]string{"url": "https://checkout.example/pay/cs_1", "session_id": "cs_1"})
	case "/v1/claim":
		if code := in["code"]; code != "" {
			if code != "ABCD-2345" {
				out(404, map[string]string{"error": "invalid_code"})
				return
			}
			if f.refunded {
				out(403, map[string]string{"error": "not_entitled"})
				return
			}
			if !f.installs[in["install_id"]] && len(f.installs) >= f.limit {
				out(409, map[string]string{"error": "install_limit"})
				return
			}
			f.installs[in["install_id"]] = true
			out(200, map[string]any{"licence": f.licence("lic_code", 14*24*time.Hour), "install_id": in["install_id"], "installs": map[string]int{"used": len(f.installs), "limit": f.limit}})
			return
		}
		if in["session_id"] != "cs_1" || in["app"] != App {
			out(404, map[string]string{"error": "unknown_session"})
			return
		}
		if !f.paid {
			out(202, map[string]string{"status": "pending"})
			return
		}
		// Every licence belongs to an install; the service refuses one without.
		if len(in["install_id"]) < 8 {
			out(400, map[string]string{"error": "install_id_required"})
			return
		}
		if !f.installs[in["install_id"]] && len(f.installs) >= f.limit {
			out(409, map[string]string{"error": "install_limit"})
			return
		}
		f.installs[in["install_id"]] = true
		out(200, map[string]any{"licence": f.licence("lic_paid", 14*24*time.Hour)})
	case "/v1/plans/" + ServiceProduct:
		out(200, map[string]any{"product": ServiceProduct, "plans": []map[string]any{
			{"plan": "monthly", "kind": "subscription", "interval": "month", "free_trial_days": nil, "price_cents": 999, "currency": "usd"},
			{"plan": "yearly", "kind": "subscription", "interval": "year", "free_trial_days": 7},
			{"plan": "lifetime-owner", "kind": "one-time", "interval": nil, "free_trial_days": nil},
		}})
	case "/v1/licence/refresh":
		if bearer == "" || in["app"] != App {
			out(401, map[string]string{"error": "unauthorized"})
			return
		}
		out(200, map[string]any{"licence": f.licence("lic_refreshed", 14*24*time.Hour)})
	case "/v1/installs":
		list := []Install{}
		for id := range f.installs {
			list = append(list, Install{InstallID: id, App: App})
		}
		out(200, Installs{Installs: list, Used: len(list), Limit: f.limit})
	case "/v1/unlink":
		delete(f.installs, in["install_id"])
		out(200, map[string]bool{"ok": true})
	case "/v1/revocations/" + ServiceProduct:
		doc, _ := SignRevocations(f.priv, Revocations{Issued: f.now.Unix(), IDs: []string{"lic_paid"}})
		_, _ = w.Write([]byte(doc + "\n"))
	default:
		out(404, map[string]string{"error": "not_found"})
	}
}

func newWorker(t *testing.T) (*fakeWorker, *Client, *Manager) {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	f := &fakeWorker{t: t, priv: priv, installs: map[string]bool{}, limit: 10, now: time.Now()}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return f, NewClient(Env{BaseURL: srv.URL}), New(t.TempDir(), []ed25519.PublicKey{pub})
}

func TestPurchaseFlowCheckoutPollClaimActivate(t *testing.T) {
	f, c, m := newWorker(t)
	ctx := context.Background()
	ps, err := c.Plans(ctx)
	if err != nil || len(ps) != 3 || ps[0].Plan != "monthly" || ps[0].FreeTrialDays != 0 || ps[1].FreeTrialDays != 7 || ps[0].PriceCents != 999 || ps[0].Currency != "USD" || ps[1].PriceCents != 0 || ps[1].Interval != "year" || ps[2].Kind != "one-time" || ps[2].FreeTrialDays != 0 {
		t.Fatalf("plans %+v %v", ps, err)
	}
	url, sess, err := c.Checkout(ctx, "monthly", "https://example.test/thanks", "https://example.test/cancel")
	if err != nil || sess != "cs_1" || !strings.HasPrefix(url, "https://") {
		t.Fatalf("checkout %q %q %v", url, sess, err)
	}
	if _, err := c.ClaimSession(ctx, sess, "install-000001", "PC"); !errors.Is(err, ErrPending) {
		t.Fatalf("unpaid claim: %v", err)
	}
	f.paid = true
	var ae *APIError
	if _, err := c.ClaimSession(ctx, sess, "", ""); !errors.As(err, &ae) || ae.Code != "install_id_required" {
		t.Fatalf("a claim without an install id must be refused: %v", err)
	}
	got, err := c.ClaimSession(ctx, sess, "install-000001", "PC")
	if err != nil {
		t.Fatal(err)
	}
	if err := m.Activate(got.Licence); err != nil || !m.Has(FeatureTheater) || !m.Status().Refreshable {
		t.Fatalf("activate: %v %+v", err, m.Status())
	}
	if _, err := c.ClaimSession(ctx, "cs_other", "install-000001", "PC"); err == nil {
		t.Error("an unknown session must fail")
	}
}

func TestLifetimeCodeInstallsLimitAndUnlink(t *testing.T) {
	f, c, m := newWorker(t)
	ctx := context.Background()
	if _, err := c.ClaimCode(ctx, "WRNG-0000", "i1", "PC"); err == nil || err.(*APIError).Code != "invalid_code" {
		t.Fatalf("wrong code: %v", err)
	}
	for _, id := range []string{"i1", "i2", "i3", "i4", "i5", "i6", "i7", "i8", "i9", "i10"} {
		got, err := c.ClaimCode(ctx, " abcd-2345 ", id, "PC "+id)
		if err != nil || got.Installs.Used == 0 {
			t.Fatalf("install %s: %v", id, err)
		}
		if id == "i1" {
			if err := m.Activate(got.Licence); err != nil || !m.Has(FeatureAll) {
				t.Fatal(err)
			}
		}
	}
	var ae *APIError
	if _, err := c.ClaimCode(ctx, "ABCD-2345", "i11", "PC 11"); !errors.As(err, &ae) || ae.Status != 409 || ae.Code != "install_limit" {
		t.Fatalf("eleventh install: %v", err)
	}
	tok, _, _ := m.Current()
	list, err := c.ListInstalls(ctx, tok)
	if err != nil || list.Used != 10 || list.Limit != 10 {
		t.Fatalf("installs %+v %v", list, err)
	}
	if err := c.Unlink(ctx, tok, "i2"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.ClaimCode(ctx, "ABCD-2345", "i11", "PC 11"); err != nil {
		t.Fatalf("after unlink: %v", err)
	}
	f.refunded = true
	if _, err := c.ClaimCode(ctx, "ABCD-2345", "i1", ""); err == nil || err.(*APIError).Status != 403 {
		t.Errorf("refunded purchase must not issue: %v", err)
	}
}

func TestRefreshGraceAndRevocationList(t *testing.T) {
	f, c, m := newWorker(t)
	ctx := context.Background()
	// A licence 2 days from expiry is due; refreshing swaps it.
	old, _ := Sign(f.priv, Claims{ID: "lic_old", Features: []Feature{FeatureAll}, Account: "acct_1", Issued: f.now.Unix(), Expires: f.now.Add(2 * 24 * time.Hour).Unix()})
	if err := m.Activate(old); err != nil || !m.DueForRefresh() {
		t.Fatalf("due: %v", err)
	}
	fresh, err := c.Refresh(ctx, old)
	if err != nil || m.Activate(fresh.Licence) != nil || m.DueForRefresh() {
		t.Fatalf("refresh: %v", err)
	}
	// Two days past expiry, offline: still unlocked, flagged as in grace.
	m.now = func() time.Time { return f.now.Add(16 * 24 * time.Hour) }
	if !m.Has(FeaturePhotos) || !m.Status().InGrace {
		t.Fatalf("in grace should unlock: %+v", m.Status())
	}
	// Beyond the grace window it stops.
	m.now = func() time.Time { return f.now.Add(22 * 24 * time.Hour) }
	if m.Has(FeaturePhotos) || m.Status().Problem == "" {
		t.Fatalf("past grace must lock: %+v", m.Status())
	}
	// A pasted key (no account) gets no grace at all.
	m.now = time.Now
	plain, _ := Sign(f.priv, Claims{ID: "gift", Features: []Feature{FeatureAll}, Issued: f.now.Unix(), Expires: f.now.Add(time.Hour).Unix()})
	if err := m.Activate(plain); err != nil {
		t.Fatal(err)
	}
	m.now = func() time.Time { return f.now.Add(2 * time.Hour) }
	if m.Has(FeatureAll) {
		t.Error("a key without an account must expire exactly on its date")
	}
	// Revocation list: a refunded licence is refused and an older list never undoes it.
	m.now = time.Now
	paid, _ := Sign(f.priv, Claims{ID: "lic_paid", Features: []Feature{FeatureAll}, Account: "acct_1", Issued: f.now.Unix(), Expires: f.now.Add(24 * time.Hour).Unix()})
	if err := m.Activate(paid); err != nil {
		t.Fatal(err)
	}
	doc, err := c.Revocations(ctx)
	if err != nil || m.UpdateRevocations(doc) != nil || m.Has(FeatureAll) {
		t.Fatalf("revocation: %v", err)
	}
	if err := m.Activate(paid); !errors.Is(err, ErrRevoked) {
		t.Errorf("re-activating a revoked licence: %v", err)
	}
}

func TestActiveEnvSwitchAndOverrides(t *testing.T) {
	doc := []byte(`{"active":"test","environments":{"test":{"baseUrl":"https://t.example/","publicKeys":[]},"live":{"baseUrl":"https://l.example","publicKeys":["SigdiZ4tG9fr8ChOcbqfGXfmQS3iuk92VtxJw0GGdJ4"]}}}`)
	e, err := activeEnv(doc, "", "")
	if err != nil || e.Name != "test" || e.BaseURL != "https://t.example" || len(e.Keys()) != 0 {
		t.Fatalf("%+v %v", e, err)
	}
	e, _ = activeEnv(doc, "live", "")
	if e.Name != "live" || len(e.Keys()) != 1 {
		t.Fatalf("%+v", e)
	}
	e, _ = activeEnv(doc, "bogus", "http://127.0.0.1:9/")
	if e.Name != "test" || e.BaseURL != "http://127.0.0.1:9" {
		t.Fatalf("%+v", e)
	}
	if env, err := ActiveEnv(); err != nil || env.BaseURL == "" {
		t.Fatalf("embedded endpoints.json: %+v %v", env, err)
	}
}

func TestShippedEndpointsAreLive(t *testing.T) {
	t.Setenv("ESL_LICENSING_ENV", "")
	t.Setenv("LICENSING_ENV", "")
	t.Setenv("ESL_LICENSING_URL", "")
	e, err := ActiveEnv()
	if err != nil || e.Name != "live" || strings.Contains(e.BaseURL, "-test") || len(e.Keys()) != 1 {
		t.Fatalf("the shipped switch must be live with exactly one pinned key: %+v %v", e, err)
	}
	if got := base64.RawURLEncoding.EncodeToString(e.Keys()[0]); got != "z9RNhJ6Qevnl3Zp3mw3nLZ-NJtcx1kmNEAU_s5m2PAQ" {
		t.Errorf("the shipped build must pin the live signing key, got %q", got)
	}
	t.Setenv("LICENSING_ENV", "test")
	if e, _ := ActiveEnv(); e.Name != "test" || len(e.Keys()) == 0 || !strings.Contains(e.BaseURL, "licensed-test.") {
		t.Errorf("override to test: %+v", e)
	}
}

func TestAReleasedBuildIgnoresDeveloperSettings(t *testing.T) {
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	t.Setenv("ESL_LICENSING_ENV", "test")
	t.Setenv("LICENSING_ENV", "test")
	t.Setenv("ESL_LICENSING_URL", "http://127.0.0.1:9")
	t.Setenv("ESL_TEST_LICENSE_PUBKEY", EncodeKey(pub))
	if _, err := SandboxKey(); err != nil || !Overridden() {
		t.Fatalf("a test may use them: %v", err)
	}
	developer = false
	defer func() { developer = true }()
	e, err := ActiveEnv()
	if err != nil || e.Name != "live" || strings.Contains(e.BaseURL, "test") || strings.Contains(e.BaseURL, "127.0.0.1") {
		t.Errorf("service %+v %v", e, err)
	}
	if _, err := SandboxKey(); err == nil || Overridden() || URLOverride() != "" {
		t.Error("a setting still counts")
	}
}

func TestOverriddenReflectsDeveloperSwitches(t *testing.T) {
	t.Setenv("ESL_LICENSING_ENV", "")
	t.Setenv("LICENSING_ENV", "")
	t.Setenv("ESL_LICENSING_URL", "")
	if Overridden() {
		t.Fatal("nothing set")
	}
	t.Setenv("LICENSING_ENV", "test")
	if !Overridden() {
		t.Fatal("LICENSING_ENV counts")
	}
}
