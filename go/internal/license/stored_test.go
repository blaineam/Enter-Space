package license

import (
	"crypto/ed25519"
	"crypto/rand"
	"os"
	"testing"
	"time"
)

func TestStoredLicenceCanBeRefreshedAfterItsGrace(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	keys := []ed25519.PublicKey{pub}
	sign := func(id, account string, exp time.Time) string {
		tok, err := Sign(priv, Claims{ID: id, Features: []Feature{FeatureAll}, Account: account, Expires: exp.Unix()})
		if err != nil {
			t.Fatal(err)
		}
		return tok
	}
	dir := t.TempDir()
	m := New(dir, keys)
	start := time.Now()
	old := sign("lic_old", "acct_1", start.Add(14*24*time.Hour))
	if err := m.Activate(old); err != nil {
		t.Fatal(err)
	}
	for _, days := range []int{15, 22, 40, 400} {
		later := func() time.Time { return start.Add(time.Duration(days) * 24 * time.Hour) }
		m.now = later
		if tok, _, ok := m.Stored(); !ok || tok != old || !m.DueForRefresh() {
			t.Errorf("day %d: the stored licence must still be offered for a refresh", days)
		}
		if days > 21 && m.Has(FeatureAll) {
			t.Errorf("day %d: it must not unlock anything", days)
		}
	}
	// The same after a restart, when it is read back as expired.
	past := New(t.TempDir(), keys)
	_ = os.WriteFile(past.tokenPath(), []byte(sign("lic_past", "acct_1", start.Add(-30*24*time.Hour))), 0o600)
	past = New(past.dir, keys)
	if _, _, ok := past.Stored(); !ok || !past.DueForRefresh() || past.Has(FeatureAll) {
		t.Error("read back from disk: due for a refresh, unlocking nothing")
	}
	m.now = time.Now
	fresh := sign("lic_fresh", "acct_1", start.Add(14*24*time.Hour))
	// Never offered: a revoked licence, a pasted key without an account, one signed by another key.
	_ = m.Activate(fresh)
	doc, _ := SignRevocations(priv, Revocations{Issued: start.Unix(), IDs: []string{"lic_fresh"}})
	if err := m.UpdateRevocations(doc); err != nil {
		t.Fatal(err)
	}
	for _, days := range []int{0, 30} {
		m.now = func() time.Time { return start.Add(time.Duration(days) * 24 * time.Hour) }
		m.mu.Lock()
		m.recheck()
		m.mu.Unlock()
		if _, _, ok := m.Stored(); ok || m.DueForRefresh() {
			t.Errorf("day %d: a revoked licence must not be refreshed", days)
		}
	}
	gift := New(t.TempDir(), keys)
	_ = gift.Activate(sign("gift", "", start.Add(time.Hour)))
	if _, _, ok := gift.Stored(); ok {
		t.Error("a key the service did not issue has nothing to refresh")
	}
	_, other, _ := ed25519.GenerateKey(rand.Reader)
	forged, _ := Sign(other, Claims{ID: "x", Features: []Feature{FeatureAll}, Account: "acct_1", Expires: start.Unix()})
	f := New(t.TempDir(), keys)
	_ = os.WriteFile(f.tokenPath(), []byte(forged), 0o600)
	if _, _, ok := New(f.dir, keys).Stored(); ok {
		t.Error("a licence signed by an unknown key must not be used")
	}
}
