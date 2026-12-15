package license

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func keypair(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return pub, priv
}

func sign(t *testing.T, priv ed25519.PrivateKey, c Claims) string {
	t.Helper()
	tok, err := Sign(priv, c)
	if err != nil {
		t.Fatal(err)
	}
	return tok
}

func TestRoundTripAndFeatures(t *testing.T) {
	pub, priv := keypair(t)
	tok := sign(t, priv, Claims{ID: "ord-1", Features: []Feature{FeatureMusic, FeatureTheater, FeatureTheater, "bogus"}, Holder: "j***@example.com"})
	c, err := Verify(tok, []ed25519.PublicKey{pub}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if !c.Has(FeatureTheater) || !c.Has(FeatureMusic) || c.Has(FeaturePhotos) {
		t.Fatalf("features wrong: %v", c.Features)
	}
	if len(c.Features) != 2 {
		t.Fatalf("duplicates and unknown features must be dropped: %v", c.Features)
	}
	if c.Holder != "j***@example.com" {
		t.Fatal("holder lost")
	}
}

func TestAllGrantsEverythingIncludingLaterFeatures(t *testing.T) {
	pub, priv := keypair(t)
	c, err := Verify(sign(t, priv, Claims{ID: "life", Features: []Feature{FeatureAll}}), []ed25519.PublicKey{pub}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range append(append([]Feature{}, Known...), "something-added-in-2028") {
		if !c.Has(f) {
			t.Fatalf("all must grant %s", f)
		}
	}
	if len(c.Granted()) != len(Known) {
		t.Fatalf("Granted lists only known features: %v", c.Granted())
	}
}

func TestRejects(t *testing.T) {
	pub, priv := keypair(t)
	other, _ := keypair(t)
	keys := []ed25519.PublicKey{pub}
	tok := sign(t, priv, Claims{ID: "a", Features: []Feature{FeatureMusic}})

	if _, err := Verify(tok, []ed25519.PublicKey{other}, time.Now()); !errors.Is(err, ErrSignature) {
		t.Fatalf("wrong key: %v", err)
	}
	for _, bad := range []string{"", "hello", "ESL1.x", "ESL2." + strings.SplitN(tok, ".", 2)[1], tok + "x", strings.Replace(tok, "ESL1", "ESL9", 1)} {
		if _, err := Verify(bad, keys, time.Now()); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
	// A tampered payload (upgrade music → all) must fail the signature.
	parts := strings.Split(tok, ".")
	forged := Claims{V: 1, ID: "a", Product: Product, Features: []Feature{FeatureAll}, Issued: 1}
	raw, _ := json.Marshal(forged)
	parts[1] = enc(raw)
	if _, err := Verify(strings.Join(parts, "."), keys, time.Now()); !errors.Is(err, ErrSignature) {
		t.Fatalf("tampered payload accepted: %v", err)
	}
}

func TestWrongProductAndExpiry(t *testing.T) {
	pub, priv := keypair(t)
	keys := []ed25519.PublicKey{pub}
	// Sign() forces the product, so craft a token for another app by hand.
	body, _ := json.Marshal(Claims{V: 1, ID: "x", Product: "enter-space-ios", Features: []Feature{FeatureAll}, Issued: 1})
	payload := prefix + "." + enc(body)
	foreign := payload + "." + enc(ed25519.Sign(priv, []byte(payload)))
	if _, err := Verify(foreign, keys, time.Now()); !errors.Is(err, ErrProduct) {
		t.Fatalf("foreign product: %v", err)
	}

	now := time.Unix(1_800_000_000, 0)
	tok := sign(t, priv, Claims{ID: "sub", Features: []Feature{FeatureAll}, Expires: now.Unix() + 100})
	if _, err := Verify(tok, keys, now); err != nil {
		t.Fatalf("valid before expiry: %v", err)
	}
	if _, err := Verify(tok, keys, now.Add(100*time.Second)); !errors.Is(err, ErrExpired) {
		t.Fatalf("expired: %v", err)
	}
}

func TestSignRequiresIDAndFeatures(t *testing.T) {
	_, priv := keypair(t)
	if _, err := Sign(priv, Claims{Features: []Feature{FeatureAll}}); err == nil {
		t.Fatal("no id accepted")
	}
	if _, err := Sign(priv, Claims{ID: "a", Features: []Feature{"bogus"}}); err == nil {
		t.Fatal("only-unknown features accepted")
	}
}

func TestKeyRotationAcceptsEitherKey(t *testing.T) {
	oldPub, oldPriv := keypair(t)
	newPub, newPriv := keypair(t)
	keys := []ed25519.PublicKey{newPub, oldPub}
	for _, p := range []ed25519.PrivateKey{oldPriv, newPriv} {
		if _, err := Verify(sign(t, p, Claims{ID: "r", Features: []Feature{FeatureDoppel}}), keys, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
}

func TestManagerLifecycle(t *testing.T) {
	pub, priv := keypair(t)
	dir := t.TempDir()
	m := New(dir, []ed25519.PublicKey{pub})
	if m.Has(FeatureTheater) || m.Status().Licensed {
		t.Fatal("unlicensed must lock everything")
	}
	if err := m.Activate("junk"); err == nil {
		t.Fatal("junk activated")
	}
	good := sign(t, priv, Claims{ID: "o1", Features: []Feature{FeatureTheater, FeatureInspector}, Holder: "Ada"})
	if err := m.Activate("  " + good + "\n"); err != nil {
		t.Fatal(err)
	}
	if !m.Has(FeatureTheater) || !m.Has(FeatureInspector) || m.Has(FeatureMusic) {
		t.Fatal("entitlements wrong")
	}
	// A bad key must not replace a good one.
	if err := m.Activate("ESL1.bad.bad"); err == nil {
		t.Fatal("bad key accepted")
	}
	if !m.Has(FeatureTheater) {
		t.Fatal("a rejected key removed the good one")
	}
	// Survives a restart.
	m2 := New(dir, []ed25519.PublicKey{pub})
	st := m2.Status()
	if !st.Licensed || st.Holder != "Ada" || st.ID != "o1" || len(st.Features) != 2 {
		t.Fatalf("status after restart: %+v", st)
	}
	if err := m2.Remove(); err != nil || m2.Has(FeatureTheater) {
		t.Fatalf("remove: %v", err)
	}
	if err := m2.Remove(); err != nil {
		t.Fatalf("removing twice: %v", err)
	}
	if New(dir, []ed25519.PublicKey{pub}).Status().Licensed {
		t.Fatal("removed license came back")
	}
}

func TestManagerExpiryJudgedAtCallTime(t *testing.T) {
	pub, priv := keypair(t)
	m := New(t.TempDir(), []ed25519.PublicKey{pub})
	base := time.Now()
	m.now = func() time.Time { return base }
	if err := m.Activate(sign(t, priv, Claims{ID: "s", Features: []Feature{FeatureAll}, Expires: base.Unix() + 60})); err != nil {
		t.Fatal(err)
	}
	if !m.Has(FeatureMusic) {
		t.Fatal("should be unlocked")
	}
	m.now = func() time.Time { return base.Add(2 * time.Minute) }
	if m.Has(FeatureMusic) {
		t.Fatal("still unlocked after expiry")
	}
	if st := m.Status(); st.Licensed || st.Problem == "" {
		t.Fatalf("status should explain expiry: %+v", st)
	}
}

func TestRevocation(t *testing.T) {
	pub, priv := keypair(t)
	keys := []ed25519.PublicKey{pub}
	dir := t.TempDir()
	m := New(dir, keys)
	if err := m.Activate(sign(t, priv, Claims{ID: "refunded", Features: []Feature{FeatureAll}})); err != nil {
		t.Fatal(err)
	}
	doc, err := SignRevocations(priv, Revocations{Issued: 200, IDs: []string{"refunded"}})
	if err != nil {
		t.Fatal(err)
	}
	if err := m.UpdateRevocations(doc); err != nil {
		t.Fatal(err)
	}
	if m.Has(FeatureMusic) || m.Status().Problem != ErrRevoked.Error() {
		t.Fatal("revoked license still in force")
	}
	// It stays revoked after a restart, and cannot be re-activated.
	if New(dir, keys).Has(FeatureMusic) {
		t.Fatal("revocation lost on restart")
	}
	if err := m.Activate(sign(t, priv, Claims{ID: "refunded", Features: []Feature{FeatureAll}})); !errors.Is(err, ErrRevoked) {
		t.Fatalf("re-activation: %v", err)
	}
	// An older list must not un-revoke; a forged list is refused.
	older, _ := SignRevocations(priv, Revocations{Issued: 100, IDs: nil})
	if err := m.UpdateRevocations(older); err != nil {
		t.Fatal(err)
	}
	if m.Has(FeatureMusic) {
		t.Fatal("an older list un-revoked the license")
	}
	_, other := keypair(t)
	forged, _ := SignRevocations(other, Revocations{Issued: 999, IDs: nil})
	if err := m.UpdateRevocations(forged); !errors.Is(err, ErrSignature) {
		t.Fatalf("forged list: %v", err)
	}
	// Other licenses are unaffected.
	if err := m.Activate(sign(t, priv, Claims{ID: "fine", Features: []Feature{FeatureMusic}})); err != nil {
		t.Fatal(err)
	}
	if !m.Has(FeatureMusic) {
		t.Fatal("unrelated license blocked")
	}
}

func TestKeyEncoding(t *testing.T) {
	pub, _ := keypair(t)
	back, err := ParseKey(EncodeKey(pub))
	if err != nil || !pub.Equal(back) {
		t.Fatal("round trip")
	}
	if _, err := ParseKey("short"); err == nil {
		t.Fatal("short key accepted")
	}
}

func TestNonCanonicalEncodingRejected(t *testing.T) {
	pub, priv := keypair(t)
	tok := sign(t, priv, Claims{ID: "a", Features: []Feature{FeatureMusic}})
	last := tok[len(tok)-1]
	alt := byte('A')
	if last == alt {
		alt = 'B'
	}
	if _, err := Verify(tok[:len(tok)-1]+string(alt), []ed25519.PublicKey{pub}, time.Now()); err == nil {
		t.Fatal("a token with altered trailing bits was accepted")
	}
}

// A key minted by server/license-worker (JavaScript, WebCrypto) must verify
// here. The vector is the worker test's "golden" output for seed 0x07 * 32;
// regenerate with `node --test server/license-worker/test/` if the format changes.
func TestWorkerMintedKeyVerifies(t *testing.T) {
	const golden = "ESL1.eyJ2IjoxLCJpZCI6ImdvbGRlbi0xIiwicCI6ImVudGVyLXNwYWNlLXdpbmRvd3MiLCJmIjpbIm11c2ljIiwidGhlYXRlciJdLCJpYXQiOjE4MDAwMDAwMDAsImgiOiJHb2xkZW4ifQ.CTf-R4tC21DqzR_zqICISW9mhdzQSacIh38NE4kaNO4Ehasbidn-rDsVStkbB2swM1sVwOSM3f0Q6HMPoQHaCQ"
	seed := make([]byte, ed25519.SeedSize)
	for i := range seed {
		seed[i] = 7
	}
	pub := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	c, err := Verify(golden, []ed25519.PublicKey{pub}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if c.ID != "golden-1" || c.Holder != "Golden" || !c.Has(FeatureMusic) || !c.Has(FeatureTheater) || c.Has(FeaturePhotos) || c.Issued != 1_800_000_000 {
		t.Fatalf("claims: %+v", c)
	}
}
