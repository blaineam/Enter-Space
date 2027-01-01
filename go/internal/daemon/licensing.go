package daemon

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/blaineam/enter-space/go/internal/desktop"
	"github.com/blaineam/enter-space/go/internal/license"
)

// The purchase and claim flow against the Licensing service. The service's
// base URL and pinned signing keys come from the embedded endpoints.json
// (test or live, one switch). Nothing here is trusted on the server's word:
// every licence is verified offline against the pinned keys by license.Manager.

// plans are the subscriptions a person can start from the app. There is one
// tier that unlocks everything. lifetime-owner is the one-time Lifetime
// purchase (the same product as Apple's Lifetime); Apple Lifetime owners get
// it free by redeeming a code instead.
var plans = map[string]bool{"monthly": true, "yearly": true, "lifetime-owner": true}

// licensingClient returns a client for the active environment, or
// license.ErrNotConfigured while that environment has no pinned signing key
// (nothing is sent anywhere until the owner has created one).
func (d *Daemon) licensingClient() (*license.Client, license.Env, error) {
	env, err := license.ActiveEnv()
	if err != nil {
		return nil, env, err
	}
	if license.NoPurchases() { // never contacts the service
		return nil, env, license.ErrNotConfigured
	}
	// A shipped build sells only against the live service. While endpoints.json
	// says anything but "live" the buttons stay hidden unless a developer overrides it.
	if env.Name != "live" && !license.Overridden() {
		return nil, env, license.ErrNotConfigured
	}
	if len(env.Keys()) == 0 && license.URLOverride() == "" {
		return nil, env, license.ErrNotConfigured
	}
	return license.NewClient(env), env, nil
}

// installID is a random id for this machine, kept next to the licence, so a
// Lifetime owner can see and free installs. It identifies nothing else.
func (d *Daemon) installID() string {
	p := filepath.Join(d.lic.Dir(), "install.id")
	if b, err := os.ReadFile(p); err == nil && len(strings.TrimSpace(string(b))) >= 16 {
		return strings.TrimSpace(string(b))
	}
	b := make([]byte, 12)
	_, _ = rand.Read(b)
	id := hex.EncodeToString(b)
	_ = os.MkdirAll(d.lic.Dir(), 0o700)
	_ = os.WriteFile(p, []byte(id+"\n"), 0o600)
	return id
}

func machineLabel() string {
	h, _ := os.Hostname()
	if h == "" {
		h = "this computer"
	}
	return h
}

// licensingErr maps a service failure to a short, honest answer for the UI.
func licensingErr(w http.ResponseWriter, err error) {
	var ae *license.APIError
	switch {
	case errors.Is(err, license.ErrNotConfigured):
		httpErr(w, http.StatusServiceUnavailable, err.Error())
	case errors.Is(err, license.ErrPending):
		w.WriteHeader(http.StatusAccepted)
		writeJSONBody(w, map[string]string{"status": "pending"})
	case errors.As(err, &ae):
		msg := map[string]string{
			"invalid_code":             "That code is not valid. It may have expired (codes last 10 minutes) or been used.",
			"install_limit":            "This purchase is already on 10 computers. Remove a computer first: open Settings → Packs on one of them (or use the Lifetime code again, which lists them), then try again.",
			"not_entitled":             "That purchase is not active (it was refunded, cancelled or has ended).",
			"plan_has_no_stripe_price": "Subscriptions can't be started yet. Please try again later.",
			"already_subscribed":       "This account already has a subscription.",
			"install_id_taken":         "This computer is already linked to a different purchase.",
			"unknown_session":          "That checkout has expired. Start it again.",
		}[ae.Code]
		if msg == "" {
			msg = "The licensing service said no (" + ae.Error() + ")."
		}
		code := ae.Status
		if code < 400 || code > 499 {
			code = http.StatusBadGateway
		}
		httpErr(w, code, msg)
	default:
		httpErr(w, http.StatusBadGateway, "Could not reach the licensing service. Check your connection and try again.")
	}
}

// getPlans tells the UI what the trial is, from the service (it has no prices:
// those are shown at checkout). Best effort, cached for ten minutes.
func (d *Daemon) getPlans(w http.ResponseWriter, r *http.Request) {
	if license.NoPurchases() {
		httpErr(w, http.StatusNotFound, "not available in this version")
		return
	}
	d.plansMu.Lock()
	cached, at := d.plansCache, d.plansAt
	d.plansMu.Unlock()
	if cached != nil && time.Since(at) < 10*time.Minute {
		writeJSON(w, cached)
		return
	}
	c, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
	defer cancel()
	ps, err := c.Plans(ctx)
	if err != nil {
		licensingErr(w, err)
		return
	}
	out := []license.Plan{}
	for _, p := range ps {
		if plans[p.Plan] {
			out = append(out, p)
		}
	}
	d.plansMu.Lock()
	d.plansCache, d.plansAt = out, time.Now()
	d.plansMu.Unlock()
	writeJSON(w, out)
}

func (d *Daemon) postCheckout(w http.ResponseWriter, r *http.Request) {
	if license.NoPurchases() {
		httpErr(w, http.StatusNotFound, "not available in this version")
		return
	}
	var body struct {
		Plan string `json:"plan"`
	}
	if err := readJSON(r, &body); err != nil || !plans[body.Plan] {
		httpErr(w, http.StatusBadRequest, "unknown pack")
		return
	}
	c, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	// An earlier purchase that has been paid by now is picked up instead of selling another.
	cctx, done := context.WithTimeout(ctx, 10*time.Second)
	claimed, _ := d.claimCheckouts(cctx, c)
	done()
	if claimed {
		writeJSON(w, d.licenseDoc())
		return
	}
	url, sess, err := c.Checkout(ctx, body.Plan, license.BuyURL+"thanks/", license.BuyURL)
	if err != nil {
		licensingErr(w, err)
		return
	}
	d.noteCheckout(sess, body.Plan)
	d.opened.Store(true)
	writeJSON(w, map[string]string{"url": url, "sessionId": sess})
}

// postClaim is polled by the UI after the checkout page was opened; it answers
// 202 until the payment is confirmed, then installs the licence.
func (d *Daemon) postClaim(w http.ResponseWriter, r *http.Request) {
	if license.NoPurchases() {
		httpErr(w, http.StatusNotFound, "not available in this version")
		return
	}
	var body struct {
		SessionID string `json:"sessionId"`
	}
	if err := readJSON(r, &body); err != nil || body.SessionID == "" {
		httpErr(w, http.StatusBadRequest, "no purchase to claim")
		return
	}
	d.claimSession(w, r, body.SessionID)
}

// claimSession claims one checkout session and installs its licence. One that
// is not paid yet stays on the list, so it is picked up by itself later.
func (d *Daemon) claimSession(w http.ResponseWriter, r *http.Request, id string) {
	c, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	d.uiClaimed.Store(now().Unix())
	got, err := c.ClaimSession(ctx, id, d.installID(), machineLabel())
	if err != nil {
		if errors.Is(err, license.ErrPending) {
			d.keepCheckout(id)
		}
		licensingErr(w, err)
		return
	}
	d.install(w, got.Licence, id)
}

// checkoutID recognises a purchase's checkout id in the key field. The page
// shown after paying has it in its address.
func checkoutID(key string) (string, bool) {
	key = strings.TrimSpace(key)
	return key, strings.HasPrefix(key, "cs_")
}

// postRedeem turns a Lifetime code from the Mac/iOS app into a licence for this install.
func (d *Daemon) postRedeem(w http.ResponseWriter, r *http.Request) {
	if license.NoPurchases() {
		httpErr(w, http.StatusNotFound, "not available in this version")
		return
	}
	var body struct {
		Code string `json:"code"`
	}
	if err := readJSON(r, &body); err != nil || len(strings.TrimSpace(body.Code)) < 8 {
		httpErr(w, http.StatusBadRequest, "enter the code from the Mac or iPhone app")
		return
	}
	c, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	got, err := c.ClaimCode(ctx, body.Code, d.installID(), machineLabel())
	if err != nil {
		licensingErr(w, err)
		return
	}
	d.install(w, got.Licence, "")
}

// install keeps a licence the service sent. session is the checkout it was bought in, if any.
func (d *Daemon) install(w http.ResponseWriter, token, session string) {
	if err := d.lic.Activate(token); err != nil {
		httpErr(w, http.StatusBadGateway, "the licence the service sent could not be verified: "+err.Error())
		return
	}
	d.noteBought(session)
	d.hub.notify()
	writeJSON(w, d.licenseDoc())
}

func (d *Daemon) getInstalls(w http.ResponseWriter, r *http.Request) {
	tok, c, ok := d.lic.Current()
	if !ok || c.Account == "" {
		writeJSON(w, map[string]any{"installs": []any{}, "used": 0, "limit": 0})
		return
	}
	cl, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	list, err := cl.ListInstalls(ctx, tok)
	if err != nil {
		licensingErr(w, err)
		return
	}
	mine := d.installID()
	for i := range list.Installs {
		list.Installs[i].This = list.Installs[i].InstallID == mine
	}
	writeJSON(w, list)
}

func (d *Daemon) postUnlink(w http.ResponseWriter, r *http.Request) {
	var body struct {
		InstallID string `json:"installId"`
	}
	if err := readJSON(r, &body); err != nil || body.InstallID == "" {
		httpErr(w, http.StatusBadRequest, "which computer?")
		return
	}
	tok, c, ok := d.lic.Current()
	if !ok || c.Account == "" {
		httpErr(w, http.StatusConflict, "this licence is not managed by the licensing service")
		return
	}
	cl, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	if err := cl.Unlink(ctx, tok, body.InstallID); err != nil {
		licensingErr(w, err)
		return
	}
	if body.InstallID == d.installID() { // freed this machine: forget the licence
		_ = d.lic.Remove()
		d.hub.notify()
	}
	writeJSON(w, d.licenseDoc())
}

// refreshLicence runs one refresh pass: swap a licence that is close to expiry
// or past it for a fresh one, and fetch the signed revocation list. The service
// decides how long after its expiry a licence can still be traded in. Failures
// are returned for logging and an earlier retry only; they never lock anyone out.
func (d *Daemon) refreshLicence(ctx context.Context) error {
	c, _, err := d.licensingClient()
	if err != nil {
		return nil // not configured: nothing to do
	}
	var first error
	// Only licences the service issued (they carry an account) are refreshed or
	// checked against its revocation list.
	if tok, _, ok := d.lic.Stored(); ok {
		if d.lic.DueForRefresh() {
			if got, err := c.Refresh(ctx, tok); err != nil {
				first = err
			} else if cur, _, ok := d.lic.Stored(); !ok || cur != tok {
				// The answer took a while, and meanwhile the person entered another key or
				// removed this one: the newer choice stands.
			} else if err := d.lic.Activate(got.Licence); err != nil {
				first = err
			} else {
				d.hub.notify()
			}
		}
		if doc, err := c.Revocations(ctx); err != nil {
			if first == nil {
				first = err
			}
		} else if err := d.lic.UpdateRevocations(doc); err != nil && first == nil {
			first = err
		} else {
			d.hub.notify()
		}
	}
	return first
}

const (
	refreshEvery = 6 * time.Hour
	retryEvery   = 15 * time.Minute // after a pass that could not reach the service
)

// unreachable tells a service that could not answer from one that said no.
func unreachable(err error) bool {
	var ae *license.APIError
	if err == nil || errors.Is(err, license.ErrPending) {
		return false
	}
	return !errors.As(err, &ae) || ae.Status >= 500 || ae.Status == http.StatusTooManyRequests
}

// licenceTimes is what the refresher remembers between passes.
type licenceTimes struct {
	last        time.Time
	soon, retry bool
}

// licencePass does what is due: claim purchases paid meanwhile, refresh the licence.
func (d *Daemon) licencePass(ctx context.Context, s *licenceTimes) error {
	t := now().Round(0) // the wall clock, so time asleep counts
	every := refreshEvery
	if s.retry {
		every = retryEvery
	}
	full := s.last.IsZero() || t.Before(s.last) || t.Sub(s.last) >= every
	if s.soon = d.opened.Swap(false) || s.soon; full || s.soon {
		s.soon = d.claimOpen(ctx)
	}
	if !full {
		return nil
	}
	err := d.refreshLicence(ctx)
	s.last, s.retry = t, unreachable(err)
	return err
}

// licenceRefresher keeps a service-issued licence fresh in the background.
func (d *Daemon) licenceRefresher(ctx context.Context, logf func(string, ...any)) {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	var s licenceTimes
	for {
		rctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		if err := d.licencePass(rctx, &s); err != nil && ctx.Err() == nil {
			logf("licence refresh: %v", err)
		}
		cancel()
		d.remindTrial(desktop.Notify)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}
