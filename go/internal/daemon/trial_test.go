package daemon

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
)

// Buying the yearly plan starts seven free days: the app knows when they end, says so once
// two days before, and forgets them after. The monthly plan has none.
func TestTrialIsRememberedAndAnnouncedOnce(t *testing.T) {
	if license.NoPurchases() {
		t.Skip("nothing to buy in this edition")
	}
	p := newPacksRig(t)
	clock := time.Now()
	old := now
	now = func() time.Time { return clock }
	t.Cleanup(func() { now = old })
	paid, limit := true, false
	srv := workerStub(t, p.priv, &paid, &limit)
	t.Setenv("ESL_LICENSING_URL", srv.URL)
	post := func(h http.HandlerFunc, body string) {
		t.Helper()
		rec := httptest.NewRecorder()
		h(rec, httptest.NewRequest("POST", "/", strings.NewReader(body)))
		if rec.Code != 200 {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
	}
	buy := func(plan string) {
		t.Helper()
		rec := httptest.NewRecorder()
		p.d.getPlans(rec, httptest.NewRequest("GET", "/", nil)) // the plans screen reads them first
		post(p.d.postCheckout, `{"plan":"`+plan+`"}`)
		post(p.d.postClaim, `{"sessionId":"cs_1"}`)
	}
	var said []string
	remind := func() { p.d.remindTrial(func(title, body string) { said = append(said, title+" | "+body) }) }

	buy("yearly")
	doc := p.d.licenseDoc()
	if doc.Trial == nil || doc.Trial.PriceCents != 4999 || doc.Trial.Currency != "USD" || !doc.Trial.Ends.Equal(clock.Add(7*24*time.Hour)) {
		t.Fatalf("trial: %+v", doc.Trial)
	}
	remind()
	if len(said) != 0 {
		t.Fatalf("too early: %v", said)
	}
	clock = clock.Add(5*24*time.Hour + time.Minute)
	remind()
	remind()
	if len(said) != 1 || !strings.Contains(said[0], "49.99 USD is charged then, unless you cancelled") || !strings.Contains(said[0], doc.Trial.Ends.Local().Format("January 2")) {
		t.Fatalf("one reminder with the day and the price: %v", said)
	}
	clock = clock.Add(3 * 24 * time.Hour)
	if p.d.licenseDoc().Trial != nil {
		t.Error("a trial that ended is no longer shown")
	}

	buy("monthly")
	if tr := p.d.licenseDoc().Trial; tr != nil {
		t.Errorf("the monthly plan has no trial: %+v", tr)
	}
	buy("yearly")
	_ = p.d.lic.Remove()
	if p.d.licenseDoc().Trial != nil {
		t.Error("no trial without its licence")
	}
}

// Someone pays, and the window or the whole app is closed before the payment is confirmed: the next
// background pass collects the licence. One that was never paid is dropped after seven days.
func TestAPaymentMadeWhileTheAppWasClosedIsCollected(t *testing.T) {
	if license.NoPurchases() {
		t.Skip("nothing to buy in this edition")
	}
	p := newPacksRig(t)
	clock := time.Now()
	old := now
	now = func() time.Time { return clock }
	t.Cleanup(func() { now = old })
	paid, limit := false, false
	srv := workerStub(t, p.priv, &paid, &limit)
	t.Setenv("ESL_LICENSING_URL", srv.URL)
	open := func() {
		p.d.getPlans(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil))
		rec := httptest.NewRecorder()
		p.d.postCheckout(rec, httptest.NewRequest("POST", "/", strings.NewReader(`{"plan":"yearly"}`)))
		if rec.Code != 200 {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
	}
	open()
	p.d.uiClaimed.Store(clock.Unix())
	paid = true
	if !p.d.claimOpen(context.Background()) || p.d.lic.Has(license.FeatureAll) {
		t.Fatal("while the window asks, the background waits")
	}
	paid = false
	p.d.uiClaimed.Store(0)
	if !p.d.claimOpen(context.Background()) || p.d.lic.Has(license.FeatureAll) {
		t.Fatal("not paid yet: nothing unlocks, and it is asked again soon")
	}
	paid = true
	p.d.plansCache = nil // as after a restart
	if p.d.claimOpen(context.Background()) || !p.d.lic.Has(license.FeatureAll) {
		t.Fatal("paid: the licence is here and nothing is left to ask")
	}
	if tr := p.d.licenseDoc().Trial; tr == nil || tr.PriceCents != 4999 {
		t.Errorf("the trial is known too: %+v", tr)
	}
	_ = p.d.lic.Remove()
	open()
	clock = clock.Add(8 * 24 * time.Hour)
	if p.d.claimOpen(context.Background()) || p.d.lic.Has(license.FeatureAll) || len(p.d.checkouts()) != 0 {
		t.Error("a week later the page has expired")
	}
}

// The background refresh asks the service for a fresh copy of the current licence. A key that
// was entered (or removed) while it waited for the answer must win.
func TestASlowRefreshDoesNotReplaceANewerLicence(t *testing.T) {
	p := newPacksRig(t)
	mint := func(id string, ttl time.Duration) string {
		tok, err := license.Sign(p.priv, license.Claims{ID: id, Features: []license.Feature{license.FeatureAll}, Account: "acct_1", Expires: time.Now().Add(ttl).Unix()})
		if err != nil {
			t.Fatal(err)
		}
		return tok
	}
	var meanwhile func()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/licence/refresh" {
			meanwhile()
			_ = json.NewEncoder(w).Encode(map[string]any{"licence": mint("lic_late", 14*24*time.Hour)})
			return
		}
		w.WriteHeader(404)
	}))
	t.Cleanup(srv.Close)
	t.Setenv("ESL_LICENSING_URL", srv.URL)
	if license.NoPurchases() {
		t.Skip("never contacts the service")
	}
	for name, c := range map[string]struct {
		do   func()
		want string
	}{
		"another key entered": {func() { _ = p.d.lic.Activate(mint("lic_new", 300*24*time.Hour)) }, "lic_new"},
		"the key removed":     {func() { _ = p.d.lic.Remove() }, ""},
	} {
		if err := p.d.lic.Activate(mint("lic_old", 24*time.Hour)); err != nil {
			t.Fatal(err)
		}
		meanwhile = c.do
		_ = p.d.refreshLicence(context.Background())
		if got := p.d.lic.Status().ID; got != c.want {
			t.Errorf("%s: %q, want %q", name, got, c.want)
		}
	}
}
