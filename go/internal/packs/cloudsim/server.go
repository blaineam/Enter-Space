// Package cloudsim is a stand-in for a cloud storage service: a WebDAV server
// over a generated library, with the behaviour that makes real storage hard on
// an app: latency, a shared bandwidth cap, a request-rate limit that answers 429
// with Retry-After, a concurrency cap, and occasional 503s. The library is
// virtual (file content is shared or patterned), so tens of thousands of files
// cost almost nothing. rclone talks to it as an ordinary WebDAV remote.
package cloudsim

import (
	"context"
	_ "embed"
	"fmt"
	"math/rand"
	"net"
	"net/http"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/webdav"
)

//go:embed testdata/sample.mp4
var sampleMP4 []byte

// SampleVideo is a real 6 second H.264/AAC clip (faststart) used for playback checks.
func SampleVideo() []byte { return sampleMP4 }

// Config sets how the storage behaves and how much it holds. Zero values mean
// "no limit" / "none".
type Config struct {
	Latency       time.Duration // added to every request
	Jitter        time.Duration // plus up to this much, random
	BytesPerSec   int64         // downstream bandwidth shared by all requests
	RatePerSec    float64       // requests per second before 429
	Burst         int           // bucket size for RatePerSec (default RatePerSec)
	MaxConcurrent int           // requests in flight before 503
	FlakyEvery    int           // every Nth request answers 503

	// Bulk filler on top of the fixed fixtures, under Archive/.
	Photos int // pictures spread over years and months
	Tracks int // songs under artists and albums
	Movies int // movies and episodes (small stand-in files)
	Seed   int64
}

// Stats counts what the app did to the storage.
type Stats struct {
	Requests     int64
	Throttled    int64 // 429s
	Unavail      int64 // 503s (flaky or over the concurrency cap)
	BytesSent    int64
	PeakInFlight int64
}

// Server is the running simulation.
type Server struct {
	cfg Config
	t   *tree
	srv *http.Server
	ln  net.Listener
	h   http.Handler

	reqs, throttled, unavail, sent, inflight, peak atomic.Int64

	rate *bucket
	bw   *bucket
	rng  *rand.Rand
	rmu  sync.Mutex
}

// New builds the library (fixtures plus filler) but does not listen yet.
func New(cfg Config) *Server {
	if cfg.Seed == 0 {
		cfg.Seed = 1
	}
	s := &Server{cfg: cfg, t: newTree(), rng: rand.New(rand.NewSource(cfg.Seed))}
	buildLibrary(s.t, cfg)
	s.h = &webdav.Handler{FileSystem: memFS{s.t}, LockSystem: webdav.NewMemLS()}
	if cfg.RatePerSec > 0 {
		b := float64(cfg.Burst)
		if b <= 0 {
			b = cfg.RatePerSec
		}
		s.rate = newBucket(cfg.RatePerSec, b)
	}
	if cfg.BytesPerSec > 0 {
		s.bw = newBucket(float64(cfg.BytesPerSec), float64(cfg.BytesPerSec)/10)
	}
	return s
}

// Start listens on a free local port and returns the base URL.
func (s *Server) Start() (string, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", err
	}
	s.ln = ln
	s.srv = &http.Server{Handler: http.HandlerFunc(s.serve)}
	go func() { _ = s.srv.Serve(ln) }()
	return "http://" + ln.Addr().String(), nil
}

// Close stops the server.
func (s *Server) Close() {
	if s.srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_ = s.srv.Shutdown(ctx)
		_ = s.srv.Close()
	}
}

// Stats returns the counters so far.
func (s *Server) Stats() Stats {
	return Stats{s.reqs.Load(), s.throttled.Load(), s.unavail.Load(), s.sent.Load(), s.peak.Load()}
}

// Has reports whether a path still exists.
func (s *Server) Has(p string) bool {
	s.t.mu.RLock()
	defer s.t.mu.RUnlock()
	return s.t.find(p) != nil
}

// Deleted lists what the app removed, in order.
func (s *Server) Deleted() []string {
	s.t.mu.RLock()
	defer s.t.mu.RUnlock()
	return append([]string(nil), s.t.deleted...)
}

// Counts returns how many files and folders the library holds.
func (s *Server) Counts() (files, dirs int) {
	s.t.mu.RLock()
	defer s.t.mu.RUnlock()
	var walk func(n *node)
	walk = func(n *node) {
		for _, k := range n.kids {
			if k.dir {
				dirs++
				walk(k)
			} else {
				files++
			}
		}
	}
	walk(s.t.root)
	return
}

func (s *Server) serve(w http.ResponseWriter, r *http.Request) {
	n := s.reqs.Add(1)
	cur := s.inflight.Add(1)
	defer s.inflight.Add(-1)
	for {
		p := s.peak.Load()
		if cur <= p || s.peak.CompareAndSwap(p, cur) {
			break
		}
	}
	if s.cfg.Latency > 0 || s.cfg.Jitter > 0 {
		d := s.cfg.Latency
		if s.cfg.Jitter > 0 {
			s.rmu.Lock()
			d += time.Duration(s.rng.Int63n(int64(s.cfg.Jitter)))
			s.rmu.Unlock()
		}
		select {
		case <-time.After(d):
		case <-r.Context().Done():
			return
		}
	}
	if s.rate != nil && !s.rate.take(1) {
		s.throttled.Add(1)
		w.Header().Set("Retry-After", "1")
		http.Error(w, "slow down", http.StatusTooManyRequests)
		return
	}
	if s.cfg.MaxConcurrent > 0 && cur > int64(s.cfg.MaxConcurrent) {
		s.unavail.Add(1)
		w.Header().Set("Retry-After", "1")
		http.Error(w, "busy", http.StatusServiceUnavailable)
		return
	}
	if s.cfg.FlakyEvery > 0 && n%int64(s.cfg.FlakyEvery) == 0 {
		s.unavail.Add(1)
		http.Error(w, "try again", http.StatusServiceUnavailable)
		return
	}
	s.h.ServeHTTP(&slowWriter{ResponseWriter: w, s: s, ctx: r.Context()}, r)
}

// slowWriter paces the response body to the shared bandwidth.
type slowWriter struct {
	http.ResponseWriter
	s   *Server
	ctx context.Context
}

func (w *slowWriter) Write(p []byte) (int, error) {
	total := 0
	for len(p) > 0 {
		chunk := p
		if len(chunk) > 16<<10 {
			chunk = chunk[:16<<10]
		}
		if w.s.bw != nil {
			if d := w.s.bw.reserve(float64(len(chunk))); d > 0 {
				select {
				case <-time.After(d):
				case <-w.ctx.Done():
					return total, w.ctx.Err()
				}
			}
		}
		// Count before writing: once the client has the bytes it may read Stats
		// immediately, so counting afterwards races with the final chunk.
		w.s.sent.Add(int64(len(chunk)))
		n, err := w.ResponseWriter.Write(chunk)
		total += n
		if n < len(chunk) {
			w.s.sent.Add(-int64(len(chunk) - n))
		}
		if err != nil {
			return total, err
		}
		p = p[len(chunk):]
	}
	return total, nil
}

func (w *slowWriter) Flush() {
	if f, ok := w.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

// bucket is a token bucket. take is all-or-nothing (rate limiting); reserve
// always succeeds and says how long to wait (bandwidth shaping).
type bucket struct {
	mu     sync.Mutex
	rate   float64
	max    float64
	tokens float64
	last   time.Time
}

func newBucket(rate, max float64) *bucket {
	return &bucket{rate: rate, max: max, tokens: max, last: time.Now()}
}

func (b *bucket) refill() {
	now := time.Now()
	b.tokens += now.Sub(b.last).Seconds() * b.rate
	if b.tokens > b.max {
		b.tokens = b.max
	}
	b.last = now
}

func (b *bucket) take(n float64) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.refill()
	if b.tokens < n {
		return false
	}
	b.tokens -= n
	return true
}

func (b *bucket) reserve(n float64) time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.refill()
	b.tokens -= n
	if b.tokens >= 0 {
		return 0
	}
	return time.Duration(-b.tokens / b.rate * float64(time.Second))
}

// ---- the library ----

var (
	artists = []string{"The Wanderers", "Nova Quartet", "Silver Lake", "Paper Tigers", "Echo Harbor", "Ruby Static", "Mono Garden", "Lunar Parade"}
	genres  = []string{"Drama", "Comedy", "Thriller", "Documentary", "Western", "Sci-Fi"}
)

func buildLibrary(t *tree, c Config) {
	day := func(y, m, d int) time.Time { return time.Date(y, time.Month(m), d, 10, 0, 0, 0, time.UTC) }
	addBlob := func(p string, data []byte, mod time.Time) {
		t.put(p, &node{size: int64(len(data)), blob: data, mod: mod})
	}
	addPat := func(p string, size int64, b byte, mod time.Time) {
		t.put(p, &node{size: size, fill: b, mod: mod})
	}

	// Fixed fixtures the click-through relies on.
	big := Picture(480, 320, 11)
	addBlob("Photos/2024/03/IMG_20240315_a.png", big, day(2024, 3, 15))
	addBlob("Photos/2024/03/IMG_20240316_b.png", Picture(120, 80, 11), day(2024, 3, 16))
	addBlob("Photos/2024/03/IMG_20240317_copy.png", big, day(2024, 3, 17))
	addBlob("Photos/2023/12/IMG_20231225_c.png", Picture(300, 300, 22), day(2023, 12, 25))
	addBlob("Music/Test Band/First Album/01 - Tone.wav", WAV(2), day(2024, 1, 1))
	addBlob("Music/Test Band/First Album/02 - Second.wav", WAV(3), day(2024, 1, 2))
	addBlob("Movies/Sample Film (2021)/Sample Film (2021).mp4", sampleMP4, day(2024, 1, 3))
	addBlob("Movies/Sample Film (2021)/Sample Film (2021).nfo", []byte("<movie><title>Sample Film</title><year>2021</year><plot>A film made for the click-through test.</plot></movie>"), day(2024, 1, 3))
	addBlob("Movies/Sample Film (2021)/Sample Film (2021).en.srt", []byte(SampleSRT), day(2024, 1, 3))
	addBlob("Music/Misc/zz tagged song.mp3", TaggedMP3("Tagged Song", "Tagged Artist", "Tagged Album", "5"), day(2024, 1, 2))
	addBlob("Movies/Sample Film (2021)/poster.png", Picture(200, 300, 33), day(2024, 1, 3))
	addBlob("Movies/Show/Season 1/Show S01E01 Pilot.mp4", append(append([]byte(nil), sampleMP4...), 0), day(2024, 1, 4)) // a byte longer: not a duplicate
	addPat("Junk/big.bin", 300_000, 7, day(2024, 1, 5))
	addBlob("Junk/small.bin", []byte("tiny"), day(2024, 1, 5))

	rng := rand.New(rand.NewSource(c.Seed))

	// Photos: a pool of distinct pictures reused across the library, in
	// Archive/Photos/<year>/<month>/. Names carry the date, like phone cameras.
	if c.Photos > 0 {
		pool := make([][]byte, 60)
		for i := range pool {
			w, h := 64+rng.Intn(64), 48+rng.Intn(48)
			pool[i] = Picture(w, h, int64(1000+i))
		}
		for i := 0; i < c.Photos; i++ {
			y, m := 2015+rng.Intn(10), 1+rng.Intn(12)
			d := 1 + rng.Intn(28)
			name := fmt.Sprintf("IMG_%04d%02d%02d_%05d.png", y, m, d, i)
			addBlob(fmt.Sprintf("Archive/Photos/%04d/%02d/%s", y, m, name), pool[rng.Intn(len(pool))], day(y, m, d))
		}
	}
	// Music: Artist/Album/NN - Title.wav sharing a few short blobs.
	if c.Tracks > 0 {
		blobs := [][]byte{WAV(1), WAV(2), WAV(3)}
		for i := 0; i < c.Tracks; i++ {
			ar := fmt.Sprintf("%s %d", artists[i%len(artists)], i/(len(artists)*40))
			al := fmt.Sprintf("Album %d", (i/10)%4+1)
			addBlob(fmt.Sprintf("Archive/Music/%s/%s/%02d - Track %d.wav", ar, al, i%10+1, i), blobs[i%3], day(2020, 1, 1+i%28))
		}
	}
	// Movies and shows: patterned stand-ins of a few MB with nothing real inside
	// (they are listed and sized, not played); episodes use S01E01 names.
	if c.Movies > 0 {
		for i := 0; i < c.Movies; i++ {
			if i%4 == 0 {
				show := fmt.Sprintf("%s Series %d", genres[i%len(genres)], i)
				for s := 1; s <= 2; s++ {
					for e := 1; e <= 6; e++ {
						addPat(fmt.Sprintf("Archive/TV/%s/Season %d/%s S%02dE%02d Episode %d.mkv", show, s, show, s, e, e), int64(40+rng.Intn(400))<<20, byte(i), day(2022, 1+s, e))
					}
				}
				continue
			}
			name := fmt.Sprintf("%s Movie %d (%d)", genres[i%len(genres)], i, 1990+rng.Intn(34))
			addPat(fmt.Sprintf("Archive/Movies/%s/%s.mkv", name, name), int64(700+rng.Intn(3000))<<20, byte(i), day(2023, 1+i%12, 1+i%28))
		}
	}
}

// TotalBytes is the combined size of every file.
func (s *Server) TotalBytes() int64 {
	s.t.mu.RLock()
	defer s.t.mu.RUnlock()
	var sum int64
	var walk func(n *node)
	walk = func(n *node) {
		for _, k := range n.kids {
			if k.dir {
				walk(k)
			} else {
				sum += k.size
			}
		}
	}
	walk(s.t.root)
	return sum
}

// Names lists the top-level folders, for diagnostics.
func (s *Server) Names() []string {
	s.t.mu.RLock()
	defer s.t.mu.RUnlock()
	out := []string{}
	for k := range s.t.root.kids {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
