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

	"github.com/blaineam/enter-space-light/internal/license"
)

// The purchase and claim flow against the Licensing service. The service's
// base URL and pinned signing keys come from the embedded endpoints.json
// (test or live, one switch). Nothing here is trusted on the server's word:
// every licence is verified offline against the pinned keys by license.Manager.

// plans are the Licensing catalog plan ids, one per pack plus the bundle.
var plans = map[string]bool{"all": true, "theater": true, "photos": true, "music": true, "doppel": true, "inspector": true}

// licensingClient returns a client for the active environment, or
// license.ErrNotConfigured while that environment has no pinned signing key
// (nothing is sent anywhere until the owner has created one).
func (d *Daemon) licensingClient() (*license.Client, license.Env, error) {
	env, err := license.ActiveEnv()
	if err != nil {
		return nil, env, err
	}
	if len(env.Keys()) == 0 && os.Getenv("ESL_LICENSING_URL") == "" {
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
			"invalid_code":  "That code is not valid. It may have expired (codes last 10 minutes) or been used.",
			"install_limit": "This purchase is already on 3 computers. Remove one from the list first.",
			"not_entitled":  "That purchase was refunded.",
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

func (d *Daemon) postCheckout(w http.ResponseWriter, r *http.Request) {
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
	url, sess, err := c.Checkout(ctx, body.Plan, license.BuyURL+"thanks/", license.BuyURL)
	if err != nil {
		licensingErr(w, err)
		return
	}
	writeJSON(w, map[string]string{"url": url, "sessionId": sess})
}

// postClaim is polled by the UI after the checkout page was opened; it answers
// 202 until the payment is confirmed, then installs the licence.
func (d *Daemon) postClaim(w http.ResponseWriter, r *http.Request) {
	var body struct {
		SessionID string `json:"sessionId"`
	}
	if err := readJSON(r, &body); err != nil || body.SessionID == "" {
		httpErr(w, http.StatusBadRequest, "no purchase to claim")
		return
	}
	c, _, err := d.licensingClient()
	if err != nil {
		licensingErr(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	got, err := c.ClaimSession(ctx, body.SessionID)
	if err != nil {
		licensingErr(w, err)
		return
	}
	d.install(w, got.Licence)
}

// postRedeem turns a Lifetime code from the Mac/iOS app into a licence for this install.
func (d *Daemon) postRedeem(w http.ResponseWriter, r *http.Request) {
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
	d.install(w, got.Licence)
}

func (d *Daemon) install(w http.ResponseWriter, token string) {
	if err := d.lic.Activate(token); err != nil {
		httpErr(w, http.StatusBadGateway, "the licence the service sent could not be verified: "+err.Error())
		return
	}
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
// (or in grace) for a fresh one, and fetch the signed revocation list. Failures
// are returned for logging only; they never lock anyone out.
func (d *Daemon) refreshLicence(ctx context.Context) error {
	c, _, err := d.licensingClient()
	if err != nil {
		return nil // not configured: nothing to do
	}
	var first error
	if tok, _, ok := d.lic.Current(); ok {
		if d.lic.DueForRefresh() {
			if got, err := c.Refresh(ctx, tok); err != nil {
				first = err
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

// licenceRefresher keeps a service-issued licence fresh in the background.
func (d *Daemon) licenceRefresher(ctx context.Context, logf func(string, ...any)) {
	t := time.NewTicker(6 * time.Hour)
	defer t.Stop()
	for {
		rctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		if err := d.refreshLicence(rctx); err != nil && ctx.Err() == nil {
			logf("licence refresh: %v", err)
		}
		cancel()
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}
