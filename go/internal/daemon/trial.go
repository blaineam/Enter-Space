package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
)

// A free trial turns into a payment by itself, so the app says so before it
// happens: on the licence card while the trial runs, and with one notification
// and a banner in its last two days (Stripe mails a reminder only for trials
// longer than seven days). The licence itself does not say that it is a trial,
// so the computer that started one remembers it. Only Stripe knows whether it
// was cancelled since, and the wording allows for that.

// trialReminder is how long before the first payment the reminder comes.
const trialReminder = 48 * time.Hour

type trial struct {
	Ends       time.Time `json:"ends"`
	PriceCents int       `json:"priceCents,omitempty"`
	Currency   string    `json:"currency,omitempty"`
	// Reminded is true once the notification was shown.
	Reminded bool `json:"reminded,omitempty"`
}

func (d *Daemon) trialFile() string { return filepath.Join(d.lic.Dir(), "trial.json") }

func (d *Daemon) saveTrial(t trial) {
	if b, err := json.Marshal(t); err == nil {
		_ = os.WriteFile(d.trialFile(), b, 0o600)
	}
}

// runningTrial is the trial started here, while it runs and its licence is in force.
func (d *Daemon) runningTrial() *trial {
	b, err := os.ReadFile(d.trialFile())
	if err != nil {
		return nil
	}
	var t trial
	if json.Unmarshal(b, &t) != nil || !t.Ends.After(now()) {
		return nil
	}
	if _, _, ok := d.lic.Current(); !ok {
		return nil
	}
	return &t
}

// checkout is a purchase page that was opened and not claimed yet. It is kept on
// disk, so a payment made while the app was closed is still collected: the
// service answers for a session during seven days.
type checkout struct {
	Plan       string    `json:"plan"`
	Opened     time.Time `json:"opened"`
	TrialDays  int       `json:"trialDays,omitempty"`
	PriceCents int       `json:"priceCents,omitempty"`
	Currency   string    `json:"currency,omitempty"`
}

const checkoutLife = 7 * 24 * time.Hour

func (d *Daemon) checkoutsFile() string { return filepath.Join(d.lic.Dir(), "checkouts.json") }

// checkouts reads the open ones; the caller holds plansMu.
func (d *Daemon) checkouts() map[string]checkout {
	m := map[string]checkout{}
	if b, err := os.ReadFile(d.checkoutsFile()); err == nil {
		_ = json.Unmarshal(b, &m)
	}
	for s, c := range m {
		if now().Sub(c.Opened) > checkoutLife {
			delete(m, s)
		}
	}
	return m
}

func (d *Daemon) saveCheckouts(m map[string]checkout) {
	if len(m) == 0 {
		_ = os.Remove(d.checkoutsFile())
	} else if b, err := json.Marshal(m); err == nil {
		_ = os.MkdirAll(d.lic.Dir(), 0o700)
		_ = os.WriteFile(d.checkoutsFile(), b, 0o600)
	}
}

// noteCheckout remembers a purchase page and the plan it sells.
func (d *Daemon) noteCheckout(session, plan string) {
	d.plansMu.Lock()
	defer d.plansMu.Unlock()
	c := checkout{Plan: plan, Opened: now()}
	for _, p := range d.plansCache {
		if p.Plan == plan {
			c.TrialDays, c.PriceCents, c.Currency = p.FreeTrialDays, p.PriceCents, p.Currency
		}
	}
	m := d.checkouts()
	m[session] = c
	d.saveCheckouts(m)
}

// keepCheckout remembers a purchase that was not started here (its id was typed
// into the key field). One that is known already keeps its plan and its date.
func (d *Daemon) keepCheckout(session string) {
	d.plansMu.Lock()
	defer d.plansMu.Unlock()
	m := d.checkouts()
	if _, known := m[session]; !known {
		m[session] = checkout{Opened: now()}
		d.saveCheckouts(m)
	}
}

// noteBought closes a checkout that was paid. It starts the trial's clock when
// the plan has one, and forgets an older trial when it has none.
func (d *Daemon) noteBought(session string) {
	d.plansMu.Lock()
	m := d.checkouts()
	c, known := m[session]
	delete(m, session)
	d.saveCheckouts(m)
	d.plansMu.Unlock()
	if !known {
		return
	}
	if c.TrialDays <= 0 {
		_ = os.Remove(d.trialFile())
		return
	}
	d.saveTrial(trial{Ends: c.Opened.Add(time.Duration(c.TrialDays) * 24 * time.Hour), PriceCents: c.PriceCents, Currency: c.Currency})
}

// claimOpen asks for the licence of every checkout that is still open, so a
// payment counts even when the window (or the app) was closed before it was
// confirmed. It returns true while a recent one is worth asking about again soon.
func (d *Daemon) claimOpen(ctx context.Context) bool {
	c, _, err := d.licensingClient()
	if err != nil {
		return false
	}
	d.plansMu.Lock()
	open := d.checkouts()
	d.plansMu.Unlock()
	if len(open) > 0 && now().Unix()-d.uiClaimed.Load() < 90 {
		return true // the window is asking every few seconds; the service allows 20 a minute
	}
	_, soon := d.claimCheckouts(ctx, c)
	return soon
}

// claimCheckouts claims what has been paid by now, whoever else is asking. soon
// is true while an open one is recent or the service could not be reached.
// With a licence that never ends in force there is nothing to gain, so nothing
// is asked.
func (d *Daemon) claimCheckouts(ctx context.Context, c *license.Client) (claimed, soon bool) {
	d.plansMu.Lock()
	open := d.checkouts()
	d.plansMu.Unlock()
	for s, co := range open {
		if _, cl, ok := d.lic.Current(); ok && cl.Expires == 0 {
			return claimed, false
		}
		got, err := c.ClaimSession(ctx, s, d.installID(), machineLabel())
		if err == nil && d.lic.Activate(got.Licence) == nil {
			d.noteBought(s)
			d.hub.notify()
			claimed = true
			continue
		}
		soon = soon || unreachable(err) || now().Sub(co.Opened) < 2*time.Hour
	}
	return claimed, soon
}

// remindTrial shows the one notification of the trial's last two days.
func (d *Daemon) remindTrial(notify func(title, body string)) {
	if license.NoPurchases() {
		return
	}
	t := d.runningTrial()
	if t == nil || t.Reminded || t.Ends.Sub(now()) > trialReminder {
		return
	}
	t.Reminded = true
	d.saveTrial(*t)
	what := "Your plan is charged then"
	if t.PriceCents > 0 {
		what = fmt.Sprintf("%d.%02d %s is charged then", t.PriceCents/100, t.PriceCents%100, t.Currency)
	}
	notify("Your free days end on "+t.Ends.Local().Format("January 2"), what+", unless you cancelled. You can cancel at link.com with the email address you paid with.")
	d.hub.notify()
}
