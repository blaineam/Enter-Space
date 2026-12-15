package cloudsim

import (
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

func start(t *testing.T, c Config) (*Server, string) {
	t.Helper()
	s := New(c)
	url, err := s.Start()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	return s, url
}

func propfind(url, path, depth string) (*http.Response, error) {
	req, _ := http.NewRequest("PROPFIND", url+"/"+path, strings.NewReader(`<?xml version="1.0"?><propfind xmlns="DAV:"><allprop/></propfind>`))
	req.Header.Set("Depth", depth)
	return http.DefaultClient.Do(req)
}

func TestLibraryShapeAndDeletes(t *testing.T) {
	s, url := start(t, Config{Photos: 500, Tracks: 120, Movies: 20})
	files, dirs := s.Counts()
	if files < 500+120+20 || dirs < 20 {
		t.Fatalf("files=%d dirs=%d", files, dirs)
	}
	if s.TotalBytes() < 300_000 || len(s.Names()) != 5 {
		t.Fatalf("bytes=%d names=%v", s.TotalBytes(), s.Names())
	}
	resp, err := propfind(url, "Photos/2024/03/", "1")
	if err != nil || resp.StatusCode != 207 {
		t.Fatalf("propfind %v %v", resp, err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	for _, n := range []string{"IMG_20240315_a.png", "IMG_20240316_b.png", "IMG_20240317_copy.png"} {
		if !strings.Contains(string(body), n) {
			t.Errorf("listing lacks %s", n)
		}
	}
	// A real video, served whole and by range.
	r, _ := http.NewRequest("GET", url+"/Movies/Sample%20Film%20(2021)/Sample%20Film%20(2021).mp4", nil)
	r.Header.Set("Range", "bytes=0-7")
	resp, err = http.DefaultClient.Do(r)
	if err != nil || resp.StatusCode != 206 {
		t.Fatalf("range %v %v", resp, err)
	}
	head, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if string(head[4:8]) != "ftyp" || len(SampleVideo()) < 50_000 {
		t.Errorf("not an mp4: %q", head)
	}
	// Read-only, except deleting.
	req, _ := http.NewRequest("PUT", url+"/new.txt", strings.NewReader("x"))
	if resp, _ := http.DefaultClient.Do(req); resp.StatusCode < 400 {
		t.Errorf("PUT allowed: %d", resp.StatusCode)
	}
	req, _ = http.NewRequest("DELETE", url+"/Junk/big.bin", nil)
	if resp, err := http.DefaultClient.Do(req); err != nil || resp.StatusCode >= 300 {
		t.Fatalf("delete %v %v", resp, err)
	}
	if s.Has("Junk/big.bin") || !s.Has("Junk/small.bin") || len(s.Deleted()) != 1 || s.Deleted()[0] != "Junk/big.bin" {
		t.Errorf("deleted %v", s.Deleted())
	}
}

func TestLatencyRateLimitBandwidthAndFlakiness(t *testing.T) {
	// Latency.
	_, url := start(t, Config{Latency: 60 * time.Millisecond})
	t0 := time.Now()
	resp, err := http.Get(url + "/Junk/small.bin")
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if time.Since(t0) < 60*time.Millisecond {
		t.Errorf("latency not applied: %v", time.Since(t0))
	}

	// Rate limit: a burst of 5, then 429 with Retry-After.
	s, url := start(t, Config{RatePerSec: 2, Burst: 5})
	codes := map[int]int{}
	for i := 0; i < 12; i++ {
		resp, err := http.Get(url + "/Junk/small.bin")
		if err != nil {
			t.Fatal(err)
		}
		if resp.StatusCode == 429 && resp.Header.Get("Retry-After") == "" {
			t.Error("429 without Retry-After")
		}
		codes[resp.StatusCode]++
		_ = resp.Body.Close()
	}
	if codes[200] < 5 || codes[429] < 4 || s.Stats().Throttled != int64(codes[429]) {
		t.Errorf("codes %v stats %+v", codes, s.Stats())
	}

	// Bandwidth: 300 KB at 600 KB/s (with a 60 KB burst) takes about 0.4 s.
	s, url = start(t, Config{BytesPerSec: 600_000})
	t0 = time.Now()
	resp, err = http.Get(url + "/Junk/big.bin")
	if err != nil {
		t.Fatal(err)
	}
	n, _ := io.Copy(io.Discard, resp.Body)
	_ = resp.Body.Close()
	if n != 300_000 || time.Since(t0) < 300*time.Millisecond || s.Stats().BytesSent < 300_000 {
		t.Errorf("read %d bytes in %v, sent %d", n, time.Since(t0), s.Stats().BytesSent)
	}

	// Flaky: every 3rd request is a 503.
	s, url = start(t, Config{FlakyEvery: 3})
	bad := 0
	for i := 0; i < 9; i++ {
		resp, _ := http.Get(url + "/Junk/small.bin")
		if resp.StatusCode == 503 {
			bad++
		}
		_ = resp.Body.Close()
	}
	if bad != 3 || s.Stats().Unavail != 3 {
		t.Errorf("flaky: %d (%+v)", bad, s.Stats())
	}
}
