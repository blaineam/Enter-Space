package packs

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/packs/cloudsim"
	"github.com/blaineam/enter-space-light/internal/rcl"
)

// These run the libraries and tools through real rclone against a simulated
// cloud: latency, a bandwidth cap, a request-rate limit that answers 429, and
// 503s now and then. ESL_SIM_SCALE=large (its own CI step) uses a much bigger
// library; the default is sized to run with the race detector.

type simScale struct{ photos, tracks, movies int }

func scale() simScale {
	if os.Getenv("ESL_SIM_SCALE") == "large" {
		return simScale{20000, 5000, 400}
	}
	return simScale{3000, 800, 80}
}

func startSim(t *testing.T, c cloudsim.Config) (*cloudsim.Server, string) {
	t.Helper()
	s := cloudsim.New(c)
	url, err := s.Start()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	return s, fmt.Sprintf(":webdav,url='%s',vendor=other:", url)
}

func cloudLike(sc simScale) cloudsim.Config {
	return cloudsim.Config{
		Latency: 15 * time.Millisecond, Jitter: 15 * time.Millisecond,
		BytesPerSec: 8 << 20,
		RatePerSec:  60, Burst: 12, // a few listings in flight overrun this, so 429s are certain
		FlakyEvery: 151,
		Photos:     sc.photos, Tracks: sc.tracks, Movies: sc.movies,
	}
}

func TestLargeLibrariesOverASlowRateLimitedCloud(t *testing.T) {
	sc := scale()
	sim, fsName := startSim(t, cloudLike(sc))
	files, _ := sim.Counts()
	var c rcl.Caller = rcl.Local{}

	for _, tc := range []struct {
		kind string
		want func(Item) bool
		n    int
	}{
		{KindPhotos, nil, sc.photos + 4},
		{KindMusic, nil, sc.tracks + 3},
		{KindTheater, nil, 0}, // movies and episodes vary; checked below
	} {
		l := OpenLibrary(tc.kind, t.TempDir())
		t0 := time.Now()
		l.Start(c, rcl.Local{}, fsName, "")
		l.Wait()
		st := l.State()
		if !st.Done || st.Error != "" || st.Skipped != 0 {
			t.Fatalf("%s scan: %+v", tc.kind, st)
		}
		// Photos also index videos (the movies and episodes), so it is a floor.
		if tc.kind == KindPhotos && (st.Items < tc.n || st.Items > files) || tc.kind == KindMusic && st.Items != tc.n {
			t.Errorf("%s indexed %d, want %d (storage has %d files)", tc.kind, st.Items, tc.n, files)
		}
		t.Logf("%s: %d items from %d files in %v", tc.kind, st.Items, st.Seen, time.Since(t0).Round(time.Millisecond))
		if tc.kind == KindPhotos {
			years := 0
			for _, y := range l.Timeline() {
				years += y.Count
			}
			if years != st.Items {
				t.Errorf("timeline adds to %d, index holds %d", years, st.Items)
			}
		}
		if tc.kind == KindTheater {
			sh := l.Theater()
			if len(sh.Movies) < sc.movies/2 || len(sh.Shows) < 5 || sh.Movies[0].Title == "" {
				t.Errorf("theater shelf: %d movies %d shows", len(sh.Movies), len(sh.Shows))
			}
		}
	}
	if st := sim.Stats(); st.Throttled == 0 || st.Unavail == 0 {
		t.Errorf("the simulation never pushed back, so retries were not exercised: %+v", st)
	} else {
		t.Logf("requests=%d 429s=%d 503s=%d peak in flight=%d (library has %d files)", st.Requests, st.Throttled, st.Unavail, st.PeakInFlight, files)
	}

	// Space Inspector totals must match the storage's own total exactly.
	var in Inspector
	in.Start(c, fsName, "")
	in.Wait()
	if s := in.State(); !s.Done || s.Bytes != sim.TotalBytes() || s.Skipped != 0 {
		t.Fatalf("inspector %+v, storage holds %d bytes", s, sim.TotalBytes())
	}
	lv, _ := in.Level("", 20)
	if len(lv.Rows) == 0 || lv.Rows[0].Name != "Archive" {
		t.Errorf("biggest top-level folder: %+v", lv.Rows)
	}
}

func TestDoppelOverASlowCloudWithoutNativeHashes(t *testing.T) {
	sim, fsName := startSim(t, cloudLike(scale()))
	var c rcl.Caller = rcl.Local{}
	// One year of the archive: many same-size pictures, no checksums from the
	// service, so equal-size files are downloaded and hashed (several at once).
	d := &Doppel{TempDir: t.TempDir()}
	t0 := time.Now()
	d.Start(c, fsName, "Archive/Photos/2023", DoppelOptions{})
	d.Wait()
	st := d.State()
	if !st.Done || st.Error != "" {
		t.Fatalf("scan %+v", st)
	}
	gs := d.Groups("")
	if len(gs) == 0 || len(gs) > 60 {
		t.Fatalf("a pool of 60 pictures gave %d exact groups", len(gs))
	}
	t.Logf("exact: %d groups, %d files hashed, %v, %+v", len(gs), st.Hashed, time.Since(t0).Round(time.Millisecond), sim.Stats())

	// Deleting through the guard removes exactly what was asked, on the service.
	victim := ""
	for _, f := range gs[0].Files {
		if !f.Keep {
			victim = f.Path
			break
		}
	}
	if _, err := d.Remove(context.Background(), c, []string{victim}); err != nil || sim.Has(victim) {
		t.Fatalf("remove %s: %v", victim, err)
	}
	if got := sim.Deleted(); len(got) != 1 || got[0] != victim {
		t.Errorf("service saw %v", got)
	}

	// Look-alikes on the fixtures, over the same throttled link.
	d2 := &Doppel{TempDir: t.TempDir()}
	d2.Start(c, fsName, "Photos/2024", DoppelOptions{Visual: true})
	d2.Wait()
	kinds := map[string]int{}
	for _, g := range d2.Groups("") {
		kinds[g.Kind]++
	}
	if kinds["exact"] != 1 || kinds["visual"] != 1 {
		t.Errorf("fixture groups %v (state %+v)", kinds, d2.State())
	}
}

func TestStreamingARealVideoAndSeekingOverASlowCloud(t *testing.T) {
	cfg := cloudLike(scale())
	cfg.Photos, cfg.Tracks, cfg.Movies = 0, 0, 0
	cfg.BytesPerSec = 400 << 10
	sim, fsName := startSim(t, cfg)
	_ = sim
	video := cloudsim.SampleVideo()
	p := "Movies/Sample Film (2021)/Sample Film (2021).mp4"

	rf := NewRangeFile(context.Background(), rcl.Local{}, fsName, p, int64(len(video)))
	defer func() { _ = rf.Close() }()
	// A player reads the header, then seeks to the end for the index and back.
	head := make([]byte, 4096)
	if _, err := io.ReadFull(rf, head); err != nil || !bytes.Equal(head, video[:4096]) {
		t.Fatalf("head: %v", err)
	}
	if _, err := rf.Seek(-2048, io.SeekEnd); err != nil {
		t.Fatal(err)
	}
	tail, _ := io.ReadAll(rf)
	if !bytes.Equal(tail, video[len(video)-2048:]) {
		t.Fatal("tail mismatch")
	}
	mid := int64(len(video) / 2)
	_, _ = rf.Seek(mid, io.SeekStart)
	t0 := time.Now()
	chunk := make([]byte, 16<<10)
	if _, err := io.ReadFull(rf, chunk); err != nil || !bytes.Equal(chunk, video[mid:mid+int64(len(chunk))]) {
		t.Fatalf("mid read: %v", err)
	}
	// Seeking read only what was needed, not the whole file.
	if sent := sim.Stats().BytesSent; sent > int64(len(video))*2 {
		t.Errorf("seeking transferred %d bytes for a %d byte file", sent, len(video))
	}
	t.Logf("seek+read in %v; %d bytes sent for a %d byte video", time.Since(t0).Round(time.Millisecond), sim.Stats().BytesSent, len(video))
}
