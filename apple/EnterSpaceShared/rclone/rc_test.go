package rclone

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
	"time"
)

// startTestRC starts the RC server on a loopback ephemeral port the way the
// app does (no TLS) and returns its base URL. Everything StartRC changes
// process-wide is put back when the test ends.
func startTestRC(t *testing.T, user, pass, customEnv string, extraEnv ...string) string {
	t.Helper()
	isolateGlobals(t, extraEnv...)
	err := StartRC("127.0.0.1:0", "", user, pass, "", "", "", "", "", "", "", "[Test]", "", customEnv)
	t.Cleanup(func() { _ = StopRC() })
	if err != nil {
		t.Fatalf("StartRC: %v", err)
	}
	if !rcServerRunning || httpserver == nil {
		t.Fatal("StartRC returned nil but the server isn't marked running")
	}
	urls := httpserver.URLs()
	if len(urls) == 0 {
		t.Fatal("RC server has no URL")
	}
	return urls[0]
}

type rcClient struct {
	base, user, pass string
	http             *http.Client
}

func (c rcClient) call(t *testing.T, method string, in map[string]any) (int, map[string]any) {
	t.Helper()
	body, _ := json.Marshal(in)
	req, err := http.NewRequest("POST", c.base+method, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if c.user != "" {
		req.SetBasicAuth(c.user, c.pass)
	}
	hc := c.http
	if hc == nil {
		hc = &http.Client{Timeout: 10 * time.Second}
	}
	resp, err := hc.Do(req)
	if err != nil {
		t.Fatalf("%s: %v", method, err)
	}
	defer resp.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

func (c rcClient) ok(t *testing.T, method string, in map[string]any) map[string]any {
	t.Helper()
	status, out := c.call(t, method, in)
	if status != http.StatusOK {
		t.Fatalf("%s: HTTP %d %v", method, status, out)
	}
	return out
}

// The main app's RC transport end to end: StartRC on loopback, then the rc
// calls the app makes — version, listing, an async sync/copy polled through
// job/status — and an error for a remote that doesn't exist.
func TestStartRCServesCalls(t *testing.T) {
	// LoadConfig's FPE tuning left over in the process must not leak into
	// the RC server's globals.
	t.Setenv("RCLONE_TRANSFERS", "1")
	t.Setenv("RCLONE_NO_UPDATE_MODTIME", "true")
	base := startTestRC(t, "", "", `{"ES_RC_CUSTOM":"set","GOMAXPROCS":"3"}`, "ES_RC_CUSTOM")
	c := rcClient{base: base}

	for _, k := range fpeOnlyEnv {
		if v, set := os.LookupEnv(k); set {
			t.Errorf("%s=%q survived StartRC", k, v)
		}
	}
	if os.Getenv("ES_RC_CUSTOM") != "set" {
		t.Error("custom env var not applied")
	}
	if got := runtime.GOMAXPROCS(0); got != 3 {
		t.Errorf("GOMAXPROCS %d, want the custom 3", got)
	}
	if os.Getenv("RCLONE_MAX_BUFFER_MEMORY") != "0" {
		t.Error("RCLONE_MAX_BUFFER_MEMORY must be forced to 0")
	}

	// Settings > Version Info shows core/version's "version". It must be a
	// plain release tag (fs/versiontag.go, no -DEV suffix from
	// fs/versionsuffix.go); ES_EXPECT_RCLONE_VERSION pins the exact release.
	v := c.ok(t, "core/version", nil)
	ver, _ := v["version"].(string)
	if !regexp.MustCompile(`^v\d+\.\d+\.\d+$`).MatchString(ver) {
		t.Fatalf("core/version: %q is not a release version (%v)", ver, v)
	}
	if want := os.Getenv("ES_EXPECT_RCLONE_VERSION"); want != "" && ver != want {
		t.Fatalf("core/version: %q, want %q", ver, want)
	}
	t.Logf("core/version reports %s", ver)

	src, dst := t.TempDir(), t.TempDir()
	writeLocal(t, src, "a.txt", "alpha")
	writeLocal(t, src, "sub/b.txt", "bravo")

	list := c.ok(t, "operations/list", map[string]any{"fs": src, "remote": "", "opt": map[string]any{"recurse": true}})
	if items, _ := list["list"].([]any); len(items) != 3 {
		t.Fatalf("operations/list: %v", list)
	}

	job := c.ok(t, "sync/copy", map[string]any{"srcFs": src, "dstFs": dst, "_async": true})
	id, ok := job["jobid"].(float64)
	if !ok {
		t.Fatalf("sync/copy _async: %v", job)
	}
	deadline := time.Now().Add(10 * time.Second)
	for {
		st := c.ok(t, "job/status", map[string]any{"jobid": id})
		if st["finished"] == true {
			if st["success"] != true {
				t.Fatalf("sync/copy failed: %v", st)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("sync/copy job never finished: %v", st)
		}
		time.Sleep(10 * time.Millisecond)
	}
	mustExistLocal(t, dst, "a.txt", "alpha")
	mustExistLocal(t, dst, "sub/b.txt", "bravo")

	status, out := c.call(t, "operations/list", map[string]any{"fs": "rcnosuchremote:", "remote": ""})
	if status == http.StatusOK || out["error"] == nil {
		t.Fatalf("listing a missing remote: HTTP %d %v", status, out)
	}
	status, out = c.call(t, "job/status", map[string]any{"jobid": 987654321})
	if status == http.StatusOK || out["error"] == nil {
		t.Fatalf("status of a job that doesn't exist: HTTP %d %v", status, out)
	}
}

// With a user and password the RC server refuses unauthenticated calls.
func TestStartRCWithAuth(t *testing.T) {
	base := startTestRC(t, "esuser", "espass", "")
	if status, _ := (rcClient{base: base}).call(t, "core/version", nil); status != http.StatusUnauthorized {
		t.Fatalf("unauthenticated call: HTTP %d, want 401", status)
	}
	if status, _ := (rcClient{base: base, user: "esuser", pass: "wrong"}).call(t, "core/version", nil); status != http.StatusUnauthorized {
		t.Fatalf("wrong password: HTTP %d, want 401", status)
	}
	(rcClient{base: base, user: "esuser", pass: "espass"}).ok(t, "rc/noop", map[string]any{"x": 1})
}

// The main app calls LoadConfig for direct operations while its RC server is
// up. That must load the config but leave the server's globals alone — the
// File Provider tuning (checkers=1, transfers=1, no-update-modtime) is what
// used to leak into every sync after a wake.
func TestLoadConfigUnderRunningRCKeepsServerGlobals(t *testing.T) {
	startTestRC(t, "", "", "", "ES_UNDER_RC")
	dataDir := t.TempDir()
	writeLocal(t, dataDir, "x.txt", "x")
	conf := filepath.Join(t.TempDir(), "rclone.conf")
	writeConf(t, conf, map[string]string{"rcloaded": dataDir})

	if err := LoadConfig(conf, t.TempDir(), `{"ES_UNDER_RC":"1"}`); err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	for _, k := range fpeOnlyEnv {
		if v, set := os.LookupEnv(k); set {
			t.Errorf("LoadConfig under a running RC server set %s=%q", k, v)
		}
	}
	if os.Getenv("ES_UNDER_RC") != "1" {
		t.Error("caller env not applied under a running RC server")
	}
	if os.Getenv("RCLONE_USE_MMAP") != "true" {
		t.Error("RC server's RCLONE_USE_MMAP was overwritten")
	}
	if info, _ := GetFileInfo("rcloaded:x.txt"); info == `{"exists":false}` {
		t.Fatal("config file not loaded under a running RC server")
	}
}

// StartRC's tempdir / chunk cutoff / logfile arguments.
func TestStartRCArguments(t *testing.T) {
	isolateGlobals(t)
	tmp := t.TempDir()
	missingLog := filepath.Join(tmp, "no-such-dir", "rc.log")
	err := StartRC("127.0.0.1:0", "", "", "", "", "", "", "", tmp, "1M", missingLog, "", "", "")
	t.Cleanup(func() { _ = StopRC() })
	if err != nil {
		t.Fatal(err)
	}
	for k, want := range map[string]string{
		"TMPDIR":                         tmp,
		"HOME":                           tmp,
		"RCLONE_STREAMING_UPLOAD_CUTOFF": "1M",
		"RCLONE_LOG_FILE":                "", // not writable: not used
	} {
		if got := os.Getenv(k); got != want {
			t.Errorf("%s = %q, want %q", k, got, want)
		}
	}
	if got := runtime.GOMAXPROCS(0); got != 2 {
		t.Errorf("GOMAXPROCS %d, want 2", got)
	}

	// A tempdir that isn't there is ignored.
	if err := StopRC(); err != nil {
		t.Fatal(err)
	}
	if rcServerRunning {
		t.Fatal("StopRC left rcServerRunning set")
	}
	if err := StartRC("127.0.0.1:0", "", "", "", "", "", "", "", filepath.Join(tmp, "absent"), "", "", "", "", ""); err != nil {
		t.Fatal(err)
	}
	if os.Getenv("TMPDIR") != tmp {
		t.Error("TMPDIR moved to a dir that doesn't exist")
	}
}

// writeSelfSignedCert writes a throwaway loopback certificate and key.
func writeSelfSignedCert(t *testing.T) (certPath, keyPath string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "127.0.0.1"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDer, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	certPath, keyPath = filepath.Join(dir, "cert.pem"), filepath.Join(dir, "key.pem")
	if err := os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDer}), 0o600); err != nil {
		t.Fatal(err)
	}
	return certPath, keyPath
}

func tlsClient() *http.Client {
	return &http.Client{
		Timeout:   10 * time.Second,
		Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}}, //nolint:gosec // loopback self-signed test cert
	}
}

// The optional HTTPS listener serves alongside the HTTP one.
func TestStartRCWithHTTPS(t *testing.T) {
	isolateGlobals(t)
	cert, key := writeSelfSignedCert(t)
	err := StartRC("127.0.0.1:0", "", "", "", cert, key, "127.0.0.1:0", "", "", "", "", "", "", "")
	t.Cleanup(func() { _ = StopRC() })
	if err != nil {
		t.Fatalf("StartRC: %v", err)
	}
	if httpsserver == nil || len(httpsserver.URLs()) == 0 {
		t.Fatal("HTTPS server not started")
	}
	(rcClient{base: httpserver.URLs()[0]}).ok(t, "core/version", nil)
	(rcClient{base: httpsserver.URLs()[0], http: tlsClient()}).ok(t, "core/version", nil)
}

// StartRC must report a listener it couldn't open. The plain-HTTP failure
// used to be overwritten by the HTTPS start's result, so with HTTPS
// configured a port clash returned nil and the app believed an RC server was
// up that never was.
func TestStartRCReportsListenFailure(t *testing.T) {
	isolateGlobals(t)
	busy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	addr := busy.Addr().String()

	t.Run("http only", func(t *testing.T) {
		err := StartRC(addr, "", "", "", "", "", "", "", "", "", "", "", "", "")
		t.Cleanup(func() { _ = StopRC() })
		if err == nil {
			t.Fatal("StartRC on a port in use returned nil")
		}
		if rcServerRunning {
			t.Fatal("rcServerRunning set although the server didn't start")
		}
	})
	t.Run("http fails, https configured", func(t *testing.T) {
		cert, key := writeSelfSignedCert(t)
		err := StartRC(addr, "", "", "", cert, key, "127.0.0.1:0", "", "", "", "", "", "", "")
		t.Cleanup(func() { _ = StopRC() })
		if err == nil {
			t.Fatal("StartRC returned nil although its HTTP listener failed")
		}
		if rcServerRunning {
			t.Fatal("rcServerRunning set although the HTTP server didn't start")
		}
	})
}

// The app runs the RC server HTTPS-only: the plain-HTTP address list is empty
// (Rclone.attemptRcloneStartup leaves listenAddress "" when it has a cert).
// That must start cleanly and report success.
func TestStartRCHTTPSOnly(t *testing.T) {
	isolateGlobals(t)
	cert, key := writeSelfSignedCert(t)
	err := StartRC("", "", "", "", cert, key, "127.0.0.1:0", "", "", "", "", "", "", "")
	t.Cleanup(func() { _ = StopRC() })
	if err != nil {
		t.Fatalf("StartRC with HTTPS only: %v", err)
	}
	if httpsserver == nil || len(httpsserver.URLs()) == 0 {
		t.Fatal("HTTPS server not started")
	}
	(rcClient{base: httpsserver.URLs()[0], http: tlsClient()}).ok(t, "core/version", nil)
	// No plain-HTTP listener: an empty address used to mean "every
	// interface, any port", a cleartext RC endpoint reachable from the LAN.
	if httpserver != nil {
		t.Fatalf("HTTPS-only StartRC also opened a plain-HTTP listener at %v", httpserver.URLs())
	}
	if !rcServerRunning {
		t.Fatal("rcServerRunning is false for a running HTTPS-only server")
	}

	// Starting again replaces the previous server instead of leaking it:
	// the old address stops answering.
	old := httpsserver.URLs()[0]
	if err := StartRC("", "", "", "", cert, key, "127.0.0.1:0", "", "", "", "", "", "", ""); err != nil {
		t.Fatalf("second StartRC: %v", err)
	}
	if httpsserver.URLs()[0] == old {
		t.Fatal("second StartRC kept the same server")
	}
	if resp, err := tlsClient().Post(old+"core/version", "application/json", strings.NewReader("{}")); err == nil {
		_ = resp.Body.Close()
		t.Fatalf("the replaced server at %s still answers", old)
	}
	// StopRC twice is harmless.
	if err := StopRC(); err != nil {
		t.Fatal(err)
	}
	if err := StopRC(); err != nil {
		t.Fatalf("second StopRC: %v", err)
	}
}
