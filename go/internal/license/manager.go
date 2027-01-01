package license

import (
	"crypto/ed25519"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Manager holds the installed license and answers entitlement questions. The
// zero value is not usable; call New.
type Manager struct {
	mu    sync.RWMutex
	dir   string
	keys  []ed25519.PublicKey
	now   func() time.Time
	token string
	c     Claims
	err   error // why the stored token is not in force, if it is not
	revs  Revocations
}

// New loads the license stored in dir, if any. keys are the trusted public keys.
func New(dir string, keys []ed25519.PublicKey) *Manager {
	m := &Manager{dir: dir, keys: keys, now: time.Now}
	if b, err := os.ReadFile(m.tokenPath()); err == nil {
		m.install(strings.TrimSpace(string(b)))
	}
	if b, err := os.ReadFile(m.revPath()); err == nil {
		if r, err := VerifyRevocations(string(b), keys); err == nil {
			m.revs = r
			m.recheck()
		}
	}
	return m
}

func (m *Manager) tokenPath() string { return filepath.Join(m.dir, "license.key") }
func (m *Manager) revPath() string   { return filepath.Join(m.dir, "revoked.list") }

// Grace is how long past its expiry a service-issued licence (one with an
// account claim) keeps working; a pasted key with no account expires exactly on its date, so
// a machine that was offline when it should have refreshed is not locked out.
const Grace = 7 * 24 * time.Hour

func (m *Manager) install(token string) {
	c, err := Verify(token, m.keys, m.now())
	if errors.Is(err, ErrExpired) && c.Account != "" && m.now().Before(time.Unix(c.Expires, 0).Add(Grace)) {
		err = nil // in grace: still unlocked, the refresher is due
	}
	m.token, m.c, m.err = token, c, err
	if err == nil && m.revs.Has(c.ID) {
		m.err = ErrRevoked
	}
}

func (m *Manager) recheck() {
	if m.token != "" {
		m.install(m.token)
	}
}

// Activate verifies and stores a pasted key. The stored key is only replaced
// when the new one is valid.
func (m *Manager) Activate(token string) error {
	token = strings.TrimSpace(token)
	c, err := Verify(token, m.keys, m.now())
	if errors.Is(err, ErrExpired) && c.Account != "" && m.now().Before(time.Unix(c.Expires, 0).Add(Grace)) {
		err = nil
	}
	if err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.revs.Has(c.ID) {
		return ErrRevoked
	}
	if err := os.MkdirAll(m.dir, 0o700); err != nil {
		return err
	}
	if err := writeAtomic(m.tokenPath(), []byte(token+"\n")); err != nil {
		return err
	}
	m.install(token)
	return nil
}

// Remove forgets the stored license.
func (m *Manager) Remove() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.token, m.c, m.err = "", Claims{}, nil
	if err := os.Remove(m.tokenPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// UpdateRevocations installs a freshly fetched signed list.
func (m *Manager) UpdateRevocations(doc string) error {
	r, err := VerifyRevocations(doc, m.keys)
	if err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if r.Issued < m.revs.Issued { // never accept an older list
		return nil
	}
	m.revs = r
	_ = os.MkdirAll(m.dir, 0o700)
	_ = writeAtomic(m.revPath(), []byte(doc+"\n"))
	m.recheck()
	return nil
}

// Has reports whether f is unlocked right now. Expiry is judged at call time.
func (m *Manager) Has(f Feature) bool {
	if NoPurchases() { // the Google Play build unlocks nothing, not even with a licence left by the direct build
		return false
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	if m.token == "" || m.err != nil {
		return false
	}
	if m.pastGrace() {
		return false
	}
	return m.c.Has(f)
}

// Status is what the UI and CLI show.
type Status struct {
	Licensed bool      `json:"licensed"`
	Holder   string    `json:"holder,omitempty"`
	ID       string    `json:"id,omitempty"`
	Features []Feature `json:"features"` // granted, in display order
	Expires  int64     `json:"expires,omitempty"`
	Problem  string    `json:"problem,omitempty"` // a stored key that is not in force, and why

	Refreshable bool `json:"refreshable,omitempty"` // issued by the Licensing service
	InGrace     bool `json:"inGrace,omitempty"`     // past its expiry but still unlocked
}

// pastGrace reports whether the installed licence has expired beyond the grace
// period. Callers hold the lock.
func (m *Manager) pastGrace() bool {
	grace := time.Duration(0)
	if m.c.Account != "" {
		grace = Grace
	}
	return m.c.Expires != 0 && !m.now().Before(time.Unix(m.c.Expires, 0).Add(grace))
}

// Current returns the installed licence token and its claims (empty when none
// is in force).
func (m *Manager) Current() (string, Claims, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.token, m.c, m.token != "" && m.err == nil && !m.pastGrace()
}

// Stored returns the licence the refresher works with: one the Licensing
// service issued (it carries an account), rightly signed and not revoked,
// however long ago it expired. It may no longer unlock anything (see Current).
func (m *Manager) Stored() (string, Claims, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	ok := m.token != "" && m.c.Account != "" && !m.revs.Has(m.c.ID) && (m.err == nil || errors.Is(m.err, ErrExpired))
	return m.token, m.c, ok
}

// DueForRefresh is true for a service-issued licence with under five days
// left, in grace, or past it.
func (m *Manager) DueForRefresh() bool {
	_, c, ok := m.Stored()
	return ok && c.Expires != 0 && time.Unix(c.Expires, 0).Sub(m.now()) < 5*24*time.Hour
}

// Status snapshots the license.
func (m *Manager) Status() Status {
	m.mu.RLock()
	defer m.mu.RUnlock()
	st := Status{Features: []Feature{}}
	if m.token == "" || NoPurchases() {
		return st
	}
	if m.err != nil {
		st.Problem = m.err.Error()
		return st
	}
	if m.pastGrace() {
		st.Problem = ErrExpired.Error()
		return st
	}
	st.Licensed, st.Holder, st.ID, st.Expires = true, m.c.Holder, m.c.ID, m.c.Expires
	st.Refreshable = m.c.Account != ""
	st.InGrace = m.c.Expires != 0 && m.now().Unix() >= m.c.Expires
	st.Features = m.c.Granted()
	return st
}

func writeAtomic(path string, b []byte) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Dir is the folder holding the stored licence and revocation list.
func (m *Manager) Dir() string { return m.dir }
