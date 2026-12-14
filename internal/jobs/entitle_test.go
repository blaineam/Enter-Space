package jobs

import (
	"errors"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/settings"
	"github.com/blaineam/enter-space-light/internal/volumes"
)

// Free tier: a refused run never reaches rclone, whatever fired it.
func TestNotEntitledJobsNeverRunAutomatically(t *testing.T) {
	mk := func(tr settings.Triggers) settings.Job {
		j := job("j")
		j.Triggers = tr
		return j
	}
	cases := map[string]settings.Triggers{
		"onStart":  {OnStart: true},
		"every":    {Every: "1h"},
		"daily":    {Daily: "02:30"},
		"onVolume": {OnVolume: &settings.VolumeMatch{ID: "USB1"}},
	}
	for name, tr := range cases {
		t.Run(name, func(t *testing.T) {
			r, rc, st, _ := setup(t, mk(tr))
			var asked []string
			r.c.Allow = func(_ settings.Job, reason string) error {
				asked = append(asked, reason)
				return errors.New("paid")
			}
			base := time.Date(2026, 11, 23, 1, 0, 0, 0, time.Local)
			ck := &clock{t: base}
			r.c.Now = ck.Now
			s := scheduler(r, st, ck)
			s.Tick()
			ck.Set(base.Add(2 * time.Hour)) // past start delay, interval and the 02:30 slot
			s.Tick()
			ck.Set(base.Add(26 * time.Hour))
			s.Tick()
			s.VolumeArrived(volumes.Volume{ID: "USB1", Label: "USB", Root: "/mnt/usb"})
			r.Wait()
			if len(rc.calls) != 0 {
				t.Fatalf("%s ran %d times without entitlement", name, len(rc.calls))
			}
			if len(asked) == 0 {
				t.Fatalf("%s: the gate was never asked", name)
			}
		})
	}
}

func TestNotEntitledManualRunIsRefusedAndTyped(t *testing.T) {
	r, rc, _, _ := setup(t, job("j"))
	r.c.Allow = func(settings.Job, string) error { return errors.New("paid") }
	err := r.Start("j", "manual", "")
	if !errors.Is(err, ErrNotEntitled) {
		t.Fatalf("manual run: %v", err)
	}
	r.Wait()
	if len(rc.calls) != 0 || r.Running("j") {
		t.Fatal("a refused run must not start")
	}
	// allowed again: runs
	r.c.Allow = nil
	if err := r.Start("j", "manual", ""); err != nil {
		t.Fatal(err)
	}
	r.Wait()
	if len(rc.calls) != 1 {
		t.Fatal("entitled run did not happen")
	}
}
