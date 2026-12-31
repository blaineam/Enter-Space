package daemon

import (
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

// noteCheckout remembers which plan a checkout page was opened for.
func (d *Daemon) noteCheckout(session, plan string) {
	d.plansMu.Lock()
	defer d.plansMu.Unlock()
	if d.checkouts == nil {
		d.checkouts = map[string]string{}
	}
	d.checkouts[session] = plan
}

// noteBought starts the trial's clock when the plan just bought has one, and
// forgets an older trial when it has none.
func (d *Daemon) noteBought(session string) {
	d.plansMu.Lock()
	id, known := d.checkouts[session]
	delete(d.checkouts, session)
	var p license.Plan
	for _, q := range d.plansCache {
		if q.Plan == id {
			p = q
		}
	}
	d.plansMu.Unlock()
	if !known {
		return
	}
	if p.FreeTrialDays <= 0 {
		_ = os.Remove(d.trialFile())
		return
	}
	d.saveTrial(trial{Ends: now().Add(time.Duration(p.FreeTrialDays) * 24 * time.Hour), PriceCents: p.PriceCents, Currency: p.Currency})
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
