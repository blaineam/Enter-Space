package packs

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"math"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/packs/fakeremote"
	"github.com/blaineam/enter-space-light/internal/rcl"
)

var t0 = time.Date(2024, 1, 1, 0, 0, 0, 0, time.UTC)

// pic draws a textured picture: many soft waves of different sizes, like the
// big shapes of a photograph. kind seeds a different arrangement.
func pic(w, h, kind int) image.Image {
	rng := rand.New(rand.NewSource(int64(kind) + 7))
	type wave struct{ fx, fy, ph, amp float64 }
	var ws []wave
	for i := 0; i < 24; i++ {
		ws = append(ws, wave{rng.Float64() * 3.5, rng.Float64() * 3.5, rng.Float64() * 6.28, 8 + rng.Float64()*14})
	}
	im := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			u, v := float64(x)/float64(w), float64(y)/float64(h)
			l := 128.0
			for _, k := range ws {
				l += k.amp * math.Sin(2*math.Pi*(k.fx*u+k.fy*v)+k.ph)
			}
			c := uint8(math.Max(0, math.Min(255, l)))
			im.Set(x, y, color.RGBA{c, c, c, 255})
		}
	}
	return im
}

func encPNG(im image.Image) []byte { var b bytes.Buffer; _ = png.Encode(&b, im); return b.Bytes() }
func encJPG(im image.Image) []byte {
	var b bytes.Buffer
	_ = jpeg.Encode(&b, im, &jpeg.Options{Quality: 60})
	return b.Bytes()
}

func TestPerceptualHashSurvivesResizeAndRecompress(t *testing.T) {
	a, _ := PerceptualHash(pic(400, 300, 0))
	b, _ := PerceptualHash(pic(120, 90, 0))
	c, err := PerceptualHashFileBytes(encJPG(pic(400, 300, 0)))
	if err != nil {
		t.Fatal(err)
	}
	other, _ := PerceptualHash(pic(400, 300, 1))
	if d := Distance(a, b); d > 6 {
		t.Errorf("resize moved the hash by %d", d)
	}
	if d := Distance(a, c); d > 6 {
		t.Errorf("recompress moved the hash by %d", d)
	}
	if d := Distance(a, other); d <= defaultThreshold {
		t.Errorf("different pictures only %d apart", d)
	}
	if _, err := PerceptualHash(image.NewRGBA(image.Rect(0, 0, 1, 1))); err == nil {
		t.Error("1px picture should be refused")
	}
	if _, err := PerceptualHashFile("/nonexistent/x.png"); err == nil {
		t.Error("missing file should error")
	}
}

// PerceptualHashFileBytes decodes in-memory data (test helper).
func PerceptualHashFileBytes(b []byte) (uint64, error) {
	im, _, err := image.Decode(bytes.NewReader(b))
	if err != nil {
		return 0, err
	}
	return PerceptualHash(im)
}

func TestIsImageAndWithin(t *testing.T) {
	for n, want := range map[string]bool{"a.JPG": true, "b.webp": true, "c.txt": false, "jpg": false, "d.tiff": true} {
		if IsImage(n) != want {
			t.Errorf("IsImage(%q) != %v", n, want)
		}
	}
	for _, c := range []struct {
		root, p string
		ok      bool
	}{{"", "a/b", true}, {"a", "a", true}, {"a", "a/b", true}, {"a", "ab", false}, {"a", "a/../b", false}, {"", "../x", false}, {"a/b", "a", false}} {
		if Within(c.root, c.p) != c.ok {
			t.Errorf("Within(%q,%q) != %v", c.root, c.p, c.ok)
		}
	}
}

func TestWalkSkipsUnreadableFolderAndStopsOnCancel(t *testing.T) {
	r := fakeremote.New()
	r.Put("a/x.txt", []byte("1"), t0, "")
	r.Put("b/y.txt", []byte("2"), t0, "")
	r.FailDir = "b"
	var dirs []string
	var bad []string
	err := Walk(context.Background(), r, "r:", "", false, func(d string, _ []Entry) error { dirs = append(dirs, d); return nil },
		func(d string, _ error) { bad = append(bad, d) })
	if err != nil || strings.Join(dirs, ",") != ",a" || strings.Join(bad, ",") != "b" {
		t.Fatalf("dirs=%v bad=%v err=%v", dirs, bad, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := Walk(ctx, r, "r:", "", false, func(string, []Entry) error { return nil }, nil); err == nil {
		t.Fatal("cancelled walk should stop")
	}
	if err := Walk(context.Background(), r, "r:", "", false, func(string, []Entry) error { return context.DeadlineExceeded }, nil); err == nil {
		t.Fatal("visit error should stop the walk")
	}
}

func TestInspector(t *testing.T) {
	r := fakeremote.New()
	r.Put("movies/big.mkv", make([]byte, 5000), t0, "")
	r.Put("movies/sub/small.txt", make([]byte, 100), t0, "")
	r.Put("docs/a.txt", make([]byte, 300), t0, "")
	r.Put("top.bin", make([]byte, 50), t0, "")
	var in Inspector
	if _, ok := in.Level("", 10); ok {
		t.Fatal("no scan yet")
	}
	in.Start(r, "r:", "")
	// Straight after Start the scan already exists, with an empty (never nil) listing.
	if lv, ok := in.Level("", 10); !ok || lv.Rows == nil || !in.State().Running && !in.State().Done {
		t.Fatalf("level right after Start: %+v ok=%v", lv, ok)
	}
	in.Wait()
	st := in.State()
	if !st.Done || st.Files != 4 || st.Bytes != 5450 || st.Folders != 3 {
		t.Fatalf("state %+v", st)
	}
	lv, ok := in.Level("", 10)
	if !ok || lv.Bytes != 5450 || lv.Rows[0].Name != "movies" || lv.Rows[0].Bytes != 5100 || !lv.Rows[0].IsDir {
		t.Fatalf("level %+v", lv)
	}
	if lv.Rows[0].Percent < 93 || lv.Rows[0].Percent > 94 {
		t.Errorf("percent %v", lv.Rows[0].Percent)
	}
	if sub, ok := in.Level("movies", 1); !ok || sub.Rows[0].Name != "big.mkv" || sub.More != 1 {
		t.Fatalf("movies level %+v ok=%v", sub, ok)
	}
	if _, ok := in.Level("nope", 5); ok {
		t.Error("unknown folder")
	}
	if _, ok := in.Level("../x", 5); ok {
		t.Error("escape")
	}
	if got := in.Forget("movies/big.mkv"); got != 5000 {
		t.Errorf("forgot %d", got)
	}
	if got := in.Forget("docs"); got != 300 {
		t.Errorf("forgot folder %d", got)
	}
	if got := in.Forget("docs"); got != 0 {
		t.Errorf("twice %d", got)
	}
	if lv, _ := in.Level("", 10); lv.Bytes != 150 {
		t.Errorf("after deletes %d", lv.Bytes)
	}
	if f, d, ok := in.Root(); !ok || f != "r:" || d != "" {
		t.Error("root")
	}
	// A second scan replaces the first; Stop is safe when idle.
	in.Start(r, "r:", "docs")
	in.Wait()
	in.Stop()
	if lv, _ := in.Level("", 10); lv.Path != "docs" {
		t.Errorf("rescan root %q", lv.Path)
	}
}

func TestInspectorKeepsOnlyTheBiggestFilesByName(t *testing.T) {
	r := fakeremote.New()
	for i := 0; i < topFiles+10; i++ {
		r.Put("d/f"+string(rune('a'+i%26))+strings.Repeat("x", i/26)+".bin", make([]byte, i+1), t0, "")
	}
	var in Inspector
	in.Start(r, "r:", "d")
	in.Wait()
	lv, _ := in.Level("", 1000)
	var rest *Row
	for i := range lv.Rows {
		if lv.Rows[i].Name == "" {
			rest = &lv.Rows[i]
		}
	}
	if len(lv.Rows) != topFiles+1 || rest == nil || rest.Files != 10 {
		t.Fatalf("rows=%d rest=%+v", len(lv.Rows), rest)
	}
	var sum int64
	for _, row := range lv.Rows {
		sum += row.Bytes
	}
	if sum != lv.Bytes {
		t.Errorf("rows add to %d, folder is %d", sum, lv.Bytes)
	}
}

func TestSuggestKeep(t *testing.T) {
	f := []DoppelFile{
		{Path: "a/photo (1).jpg", Name: "photo (1).jpg", Size: 10, ModTime: t0.Add(time.Hour)},
		{Path: "a/photo.jpg", Name: "photo.jpg", Size: 30, ModTime: t0},
		{Path: "b/p.jpg", Name: "p.jpg", Size: 20, ModTime: t0.Add(2 * time.Hour)},
	}
	for rule, want := range map[string]string{KeepOldest: "a/photo.jpg", KeepNewest: "b/p.jpg", KeepLargest: "a/photo.jpg", KeepShortest: "b/p.jpg"} {
		SuggestKeep(f, rule)
		kept := 0
		for _, x := range f {
			if x.Keep {
				kept++
				if x.Path != want {
					t.Errorf("%s kept %s, want %s", rule, x.Path, want)
				}
			}
		}
		if kept != 1 {
			t.Errorf("%s kept %d", rule, kept)
		}
	}
	SuggestKeep(nil, KeepOldest)
	if ValidRule("bogus") || !ValidRule(KeepNewest) {
		t.Error("ValidRule")
	}
}

func scanDoppel(t *testing.T, r rcl.Caller, opt DoppelOptions) *Doppel {
	t.Helper()
	d := &Doppel{TempDir: t.TempDir()}
	d.Start(r, "r:", "", opt)
	d.Wait()
	if s := d.State(); !s.Done || s.Error != "" {
		t.Fatalf("scan state %+v", s)
	}
	return d
}

func TestDoppelExactWithAndWithoutNativeHashes(t *testing.T) {
	r := fakeremote.New()
	r.Put("a/one.bin", []byte("same-content"), t0, "h1") // native hash
	r.Put("b/one copy.bin", []byte("same-content"), t0.Add(time.Hour), "h1")
	r.Put("c/x.dat", []byte("nohash-aa"), t0, "") // no native hash, same size and bytes
	r.Put("c/y.dat", []byte("nohash-aa"), t0.Add(time.Hour), "")
	r.Put("c/z.dat", []byte("nohash-bb"), t0, "") // same size, different bytes
	r.Put("c/solo.dat", []byte("unique-size-1234"), t0, "")
	r.Put("empty1", nil, t0, "")
	r.Put("empty2", nil, t0, "")
	d := scanDoppel(t, r, DoppelOptions{})
	gs := d.Groups("")
	if len(gs) != 2 {
		t.Fatalf("groups: %+v", gs)
	}
	for _, g := range gs {
		if g.Kind != "exact" || len(g.Files) != 2 || g.Wasted != g.Files[0].Size {
			t.Errorf("group %+v", g)
		}
	}
	if r.Called("operations/hashsumfile") != 3 { // x, y and z share a size; solo and hashed ones are never downloaded
		t.Errorf("downloaded hashes %d times", r.Called("operations/hashsumfile"))
	}
	if d.State().Groups != 2 || d.State().Wasted != int64(len("same-content")+len("nohash-aa")) {
		t.Errorf("state %+v", d.State())
	}
	// Newest-keep flips the suggestion.
	for _, g := range d.Groups(KeepNewest) {
		for _, f := range g.Files {
			if f.Keep && f.ModTime.Equal(t0) {
				t.Errorf("newest rule kept the old file %s", f.Path)
			}
		}
	}
}

func TestDoppelVisual(t *testing.T) {
	r := fakeremote.New()
	big := pic(400, 300, 0)
	r.Put("p/orig.png", encPNG(big), t0, "m1")
	r.Put("p/small.png", encPNG(pic(100, 75, 0)), t0.Add(time.Hour), "m2")
	r.Put("p/resaved.jpg", encJPG(big), t0.Add(2*time.Hour), "m3")
	r.Put("p/other.png", encPNG(pic(400, 300, 1)), t0, "m4")
	r.Put("p/notes.txt", []byte("hello"), t0, "m5")
	r.Put("p/broken.png", []byte("not a picture"), t0, "m6")
	d := scanDoppel(t, r, DoppelOptions{Visual: true})
	gs := d.Groups("")
	if len(gs) != 1 || gs[0].Kind != "visual" || len(gs[0].Files) != 3 {
		t.Fatalf("groups %+v", gs)
	}
	// Largest file is kept for look-alikes.
	var kept string
	for _, f := range gs[0].Files {
		if f.Keep {
			kept = f.Path
		}
	}
	if kept != "p/orig.png" {
		t.Errorf("kept %s", kept)
	}
	if d.State().Skipped != 1 { // the broken picture
		t.Errorf("skipped %d", d.State().Skipped)
	}
	// Without Visual the same tree has no groups.
	if gs := scanDoppel(t, r, DoppelOptions{}).Groups(""); len(gs) != 0 {
		t.Errorf("exact-only found %+v", gs)
	}
	// Exact copies inside a look-alike cluster ride along instead of forming a second group.
	r.Put("p/orig-copy.png", encPNG(big), t0, "m1")
	gs = scanDoppel(t, r, DoppelOptions{Visual: true}).Groups("")
	kinds := map[string]int{}
	for _, g := range gs {
		kinds[g.Kind]++
	}
	if kinds["exact"] != 1 || kinds["visual"] != 1 {
		t.Errorf("kinds %v", kinds)
	}
}

func TestDoppelRemoveGuards(t *testing.T) {
	r := fakeremote.New()
	r.Put("a/1.bin", []byte("dup-dup"), t0, "h")
	r.Put("a/2.bin", []byte("dup-dup"), t0, "h")
	r.Put("a/3.bin", []byte("dup-dup"), t0, "h")
	r.Put("a/keep.bin", []byte("other-1"), t0, "k")
	d := scanDoppel(t, r, DoppelOptions{})
	ctx := context.Background()
	if _, err := d.Remove(ctx, r, nil); err == nil {
		t.Error("empty selection")
	}
	if _, err := d.Remove(ctx, r, []string{"a/keep.bin"}); err == nil || !strings.Contains(err.Error(), "not a duplicate") {
		t.Errorf("non-duplicate: %v", err)
	}
	if _, err := d.Remove(ctx, r, []string{"a/1.bin", "a/2.bin", "a/3.bin"}); err == nil || !strings.Contains(err.Error(), "every copy") {
		t.Errorf("whole group: %v", err)
	}
	if !r.Has("a/1.bin") || !r.Has("a/2.bin") || !r.Has("a/3.bin") {
		t.Fatal("a guarded delete still removed files")
	}
	freed, err := d.Remove(ctx, r, []string{"a/1.bin", "a/2.bin"})
	if err != nil || freed != 14 || r.Has("a/1.bin") || !r.Has("a/3.bin") {
		t.Fatalf("freed=%d err=%v", freed, err)
	}
	if len(d.Groups("")) != 0 { // one file left: no longer a duplicate
		t.Error("group should be gone")
	}
	// A delete the storage refuses is reported, not swallowed.
	r2 := fakeremote.New()
	r2.Put("x/1", []byte("zzzz"), t0, "h")
	r2.Put("x/2", []byte("zzzz"), t0, "h")
	d2 := scanDoppel(t, r2, DoppelOptions{})
	delete(r2.Files, "x/2")
	if _, err := d2.Remove(ctx, r2, []string{"x/2"}); err == nil {
		t.Error("delete error must surface")
	}
}

func TestScanCanBeStopped(t *testing.T) {
	r := fakeremote.New()
	for i := 0; i < 50; i++ {
		r.Put("d"+string(rune('a'+i%20))+"/f"+string(rune('a'+i))+".bin", []byte("x"), t0, "")
	}
	d := &Doppel{}
	d.Start(r, "r:", "", DoppelOptions{})
	d.Stop()
	s := d.State()
	if s.Running {
		t.Fatal("still running after Stop")
	}
	var j Job
	j.Wait()
	j.Stop()
}

func TestDelete(t *testing.T) {
	r := fakeremote.New()
	r.Put("d/a", []byte("1"), t0, "")
	r.Put("d/b", []byte("1"), t0, "")
	if err := Delete(context.Background(), r, "r:", "d", true); err != nil || r.Has("d/a") {
		t.Fatalf("purge: %v", err)
	}
	if err := Delete(context.Background(), r, "r:", "gone", false); err == nil {
		t.Fatal("missing file should error")
	}
}

func decodeConfig(b []byte) (image.Config, string, error) {
	return image.DecodeConfig(bytes.NewReader(b))
}

func TestDoppelHashCacheMakesRescansInstantAndNeverTrustsAChangedFile(t *testing.T) {
	r := fakeremote.New()
	r.Put("c/x.dat", []byte("nohash-aa"), t0, "")
	r.Put("c/y.dat", []byte("nohash-aa"), t0.Add(time.Hour), "")
	big := pic(400, 300, 0)
	r.Put("p/orig.png", encPNG(big), t0, "")
	r.Put("p/small.png", encPNG(pic(100, 75, 0)), t0.Add(time.Hour), "")
	cache := filepath.Join(t.TempDir(), "hashes.json")
	scan := func() *Doppel {
		d := &Doppel{TempDir: t.TempDir(), CachePath: cache}
		d.Start(r, "r:", "", DoppelOptions{Visual: true})
		d.Wait()
		return d
	}
	first := scan()
	if first.State().Cached != 0 || r.Called("operations/hashsumfile") != 2 {
		t.Fatalf("first scan: %+v downloads %d", first.State(), r.Called("operations/hashsumfile"))
	}
	copies := r.Called("operations/copyfile")
	second := scan()
	if r.Called("operations/hashsumfile") != 2 || r.Called("operations/copyfile") != copies {
		t.Errorf("a rescan downloaded again: hashes %d copies %d (was %d)", r.Called("operations/hashsumfile"), r.Called("operations/copyfile"), copies)
	}
	if second.State().Cached != 4 || len(second.Groups("")) != len(first.Groups("")) || len(second.Groups("")) != 2 {
		t.Errorf("cached %d, groups %d vs %d", second.State().Cached, len(second.Groups("")), len(first.Groups("")))
	}
	// A file that changed (new modification time) is read again, and the old answer is not reused.
	r.Put("c/y.dat", []byte("nohash-bb"), t0.Add(3*time.Hour), "")
	third := scan()
	if r.Called("operations/hashsumfile") != 3 || len(third.Groups("")) != 1 {
		t.Errorf("changed file: downloads %d groups %+v", r.Called("operations/hashsumfile"), third.Groups(""))
	}
	// A damaged cache file is just an empty cache.
	if err := os.WriteFile(cache, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if fourth := scan(); fourth.State().Error != "" || fourth.State().Cached != 0 {
		t.Errorf("damaged cache: %+v", fourth.State())
	}
}
