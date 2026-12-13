//go:build e2e

// Browser click-through of the paid tabs. It starts the real daemon in a
// sandbox over a seeded local folder, then drives the settings window in a real
// Chrome with scripts/ui-smoke.mjs (Playwright). Opt in with ESL_E2E_UI=1 and
// run it alone, in its own process:
//
//	ESL_E2E_UI=1 go test -tags e2e -run TestE2EPacksUI -v ./internal/daemon
//
// CI runs it on a Windows runner. It never runs on a developer's own machine
// unless asked, because it opens a browser.
package daemon_test

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/client"
	"github.com/blaineam/enter-space-light/internal/daemon"
	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/packs/cloudsim"
)

func TestE2EPacksUI(t *testing.T) {
	if os.Getenv("ESL_E2E_UI") == "" {
		t.Skip("set ESL_E2E_UI=1 to drive the settings window in a browser")
	}
	home, err := os.MkdirTemp("", "esl-ui-")
	must(t, err)
	t.Cleanup(func() { _ = os.RemoveAll(home) })
	t.Setenv("ESL_HOME", home)
	t.Setenv("RCLONE_CONFIG", filepath.Join(home, "decoy", "rclone.conf"))

	// The storage is either a seeded local folder (default) or, with
	// ESL_UI_BACKEND=sim, a simulated cloud with latency, a bandwidth cap, rate
	// limiting and a large archive around the same fixtures.
	var root string
	var sim *cloudsim.Server
	if os.Getenv("ESL_UI_BACKEND") == "sim" {
		sim = cloudsim.New(cloudsim.Config{
			Latency: 20 * time.Millisecond, Jitter: 20 * time.Millisecond, BytesPerSec: 4 << 20,
			RatePerSec: 80, Burst: 16, FlakyEvery: 211, Photos: 1500, Tracks: 400, Movies: 40,
		})
		u, err := sim.Start()
		must(t, err)
		t.Cleanup(sim.Close)
		write(t, filepath.Join(home, "rclone.conf"), fmt.Sprintf("[media]\ntype = webdav\nurl = %s\nvendor = other\n", u))
	} else {
		root = filepath.Join(home, "media")
		put := func(rel string, data []byte) { write(t, filepath.Join(root, filepath.FromSlash(rel)), string(data)) }
		big := cloudsim.Picture(480, 320, 11)
		put("Photos/2024/03/IMG_20240315_a.png", big)
		put("Photos/2024/03/IMG_20240316_b.png", cloudsim.Picture(120, 80, 11)) // same picture, smaller: a look-alike
		put("Photos/2024/03/IMG_20240317_copy.png", big)                        // byte-identical copy
		put("Photos/2023/12/IMG_20231225_c.png", cloudsim.Picture(300, 300, 22))
		put("Music/Test Band/First Album/01 - Tone.wav", cloudsim.WAV(2))
		put("Music/Test Band/First Album/02 - Second.wav", cloudsim.WAV(3))
		put("Movies/Sample Film (2021)/Sample Film (2021).mp4", cloudsim.SampleVideo())
		put("Movies/Sample Film (2021)/Sample Film (2021).nfo", []byte("<movie><title>Sample Film</title><year>2021</year><plot>A film made for the click-through test.</plot></movie>"))
		put("Movies/Sample Film (2021)/Sample Film (2021).en.srt", []byte(cloudsim.SampleSRT))
		put("Music/Misc/zz tagged song.mp3", cloudsim.TaggedMP3("Tagged Song", "Tagged Artist", "Tagged Album", "5"))
		put("Movies/Sample Film (2021)/poster.png", cloudsim.Picture(200, 300, 33))
		put("Movies/Show/Season 1/Show S01E01 Pilot.mp4", append(cloudsim.SampleVideo(), 0)) // differs by a byte, so Doppel does not call it a copy
		put("Junk/big.bin", bytes.Repeat([]byte{7}, 300_000))
		put("Junk/small.bin", []byte("tiny"))
		write(t, filepath.Join(home, "rclone.conf"), fmt.Sprintf("[media]\ntype = alias\nremote = %s\n", root))
	}

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	must(t, err)
	t.Setenv("ESL_TEST_LICENSE_PUBKEY", license.EncodeKey(pub))
	// A stand-in for the licensing service so the page never reaches the real
	// one: it only answers what the screens ask before anyone buys.
	svc := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/plans/enterspace-light" {
			_, _ = w.Write([]byte(`{"plans":[{"plan":"monthly","kind":"subscription","interval":"month","free_trial_days":7,"price_cents":999,"currency":"usd"},{"plan":"yearly","kind":"subscription","interval":"year","free_trial_days":7,"price_cents":4999,"currency":"usd"},{"plan":"lifetime-owner","kind":"one-time","free_trial_days":null,"price_cents":14999,"currency":"usd"}]}`))
			return
		}
		http.NotFound(w, r)
	}))
	t.Cleanup(svc.Close)
	t.Setenv("ESL_LICENSING_URL", svc.URL)
	key, err := license.Sign(priv, license.Claims{ID: "ui-smoke", Features: []license.Feature{license.FeatureAll}})
	must(t, err)

	go func() { _ = daemon.Run(daemon.Options{Tray: false}) }()
	var c *client.Client
	eventually(t, 30*time.Second, "the daemon API", func() bool {
		var err error
		c, err = client.Connect()
		return err == nil
	})
	login, err := c.LoginURL()
	must(t, err)

	shots := os.Getenv("ESL_UI_SHOTS")
	if shots == "" {
		shots = filepath.Join(home, "shots")
	}
	cmd := exec.Command("node", filepath.Join(repoRoot(t), "scripts", "ui-smoke.mjs"))
	cmd.Env = append(os.Environ(), "ESL_LOGIN_URL="+login, "ESL_LICENSE_KEY="+key, "ESL_MEDIA_ROOT="+root, "ESL_UI_SHOTS="+shots, "ESL_EXPECT_VIDEO=1")
	if sim != nil {
		// Doppel looks at one folder (downloading a whole archive through a
		// throttled link is a different test); everything else sees all of it.
		cmd.Env = append(cmd.Env, "ESL_UI_DOPPEL_PATH=Photos/2024")
	}
	out, err := cmd.CombinedOutput()
	t.Logf("%s", out)
	if err != nil {
		t.Fatalf("browser click-through failed: %v", err)
	}
	if !strings.Contains(string(out), "UI SMOKE OK") {
		t.Fatal("script ended without its OK line")
	}
	if sim != nil {
		// The app deleted exactly what the click-through asked it to, and
		// left the originals.
		gone := map[string]bool{}
		for _, p := range sim.Deleted() {
			gone[p] = true
		}
		if !gone["Junk/big.bin"] || gone["Junk/small.bin"] || !gone["Photos/2024/03/IMG_20240317_copy.png"] || !gone["Photos/2024/03/IMG_20240316_b.png"] || gone["Photos/2024/03/IMG_20240315_a.png"] || len(gone) != 3 {
			t.Fatalf("the storage saw these deletes: %v", sim.Deleted())
		}
		st := sim.Stats()
		t.Logf("simulated cloud: %d requests, %d rate-limited, %d unavailable, %d KB sent", st.Requests, st.Throttled, st.Unavail, st.BytesSent/1024)
		if st.Throttled == 0 {
			t.Error("the rate limit was never hit, so retries were not exercised")
		}
	}
}

func repoRoot(t *testing.T) string {
	t.Helper()
	d, err := os.Getwd()
	must(t, err)
	for i := 0; i < 5; i++ {
		if _, err := os.Stat(filepath.Join(d, "go.mod")); err == nil {
			return d
		}
		d = filepath.Dir(d)
	}
	t.Fatal("no go.mod above the test")
	return ""
}
