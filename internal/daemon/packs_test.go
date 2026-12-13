package daemon

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/packs/fakeremote"
)

var tm = time.Date(2024, 1, 1, 0, 0, 0, 0, time.UTC)

type packsRig struct {
	d    *Daemon
	mux  *http.ServeMux
	priv ed25519.PrivateKey
	r    *fakeremote.Remote
}

func newPacksRig(t *testing.T) *packsRig {
	t.Helper()
	d, priv := licenseDaemon(t)
	r := fakeremote.New()
	d.rc = r
	d.libs.dir = t.TempDir()
	mux := http.NewServeMux()
	d.registerPacks(mux)
	t.Cleanup(func() { d.insp.Stop(); d.dop.Stop(); d.libs.stopAll() })
	return &packsRig{d, mux, priv, r}
}

func (p *packsRig) do(method, url, body string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	p.mux.ServeHTTP(rec, httptest.NewRequest(method, url, strings.NewReader(body)))
	return rec
}

func (p *packsRig) unlock(t *testing.T, f ...license.Feature) {
	t.Helper()
	tok, err := license.Sign(p.priv, license.Claims{ID: "o", Features: f})
	if err != nil {
		t.Fatal(err)
	}
	if err := p.d.lic.Activate(tok); err != nil {
		t.Fatal(err)
	}
}

func TestPaidRoutesAnswer402WithoutThePack(t *testing.T) {
	p := newPacksRig(t)
	routes := []struct{ method, url, body, feature string }{
		{"POST", "/api/inspector/scan", `{"fs":"r:"}`, "inspector"},
		{"GET", "/api/inspector/state", "", "inspector"},
		{"POST", "/api/inspector/stop", "", "inspector"},
		{"GET", "/api/inspector/level", "", "inspector"},
		{"POST", "/api/inspector/delete", `{"items":[]}`, "inspector"},
		{"POST", "/api/doppel/scan", `{"fs":"r:"}`, "doppel"},
		{"GET", "/api/doppel/state", "", "doppel"},
		{"POST", "/api/doppel/stop", "", "doppel"},
		{"GET", "/api/doppel/groups", "", "doppel"},
		{"POST", "/api/doppel/delete", `{"paths":["a"]}`, "doppel"},
		{"POST", "/api/photos/scan", `{"fs":"r:"}`, "photos"},
		{"GET", "/api/photos/state", "", "photos"},
		{"POST", "/api/photos/stop", "", "photos"},
		{"GET", "/api/photos/stream?path=a.jpg", "", "photos"},
		{"GET", "/api/photos/thumb?path=a.jpg", "", "photos"},
		{"GET", "/api/photos/timeline", "", "photos"},
		{"GET", "/api/photos/month?year=2024&month=1", "", "photos"},
		{"GET", "/api/photos/albums", "", "photos"},
		{"GET", "/api/photos/folder?path=x", "", "photos"},
		{"POST", "/api/music/scan", `{"fs":"r:"}`, "music"},
		{"GET", "/api/music/state", "", "music"},
		{"POST", "/api/music/stop", "", "music"},
		{"GET", "/api/music/stream?path=a.mp3", "", "music"},
		{"GET", "/api/music/artists", "", "music"},
		{"GET", "/api/music/tracks?artist=a", "", "music"},
		{"GET", "/api/music/search?q=a", "", "music"},
		{"GET", "/api/music/playlists", "", "music"},
		{"PUT", "/api/music/playlists", `{"name":"x"}`, "music"},
		{"DELETE", "/api/music/playlists?name=x", "", "music"},
		{"POST", "/api/theater/scan", `{"fs":"r:"}`, "theater"},
		{"GET", "/api/theater/state", "", "theater"},
		{"POST", "/api/theater/stop", "", "theater"},
		{"GET", "/api/theater/stream?path=a.mkv", "", "theater"},
		{"GET", "/api/theater/thumb?path=a.jpg", "", "theater"},
		{"GET", "/api/theater/shelf", "", "theater"},
		{"POST", "/api/theater/progress", `{"path":"a.mkv"}`, "theater"},
		{"GET", "/api/theater/search?q=a", "", "theater"},
		{"GET", "/api/theater/subtitle?path=a.mkv&n=0", "", "theater"},
		{"POST", "/api/music/played", `{"path":"a.mp3"}`, "music"},
		{"GET", "/api/music/history", "", "music"},
	}
	check := func(unlocked string) {
		for _, rt := range routes {
			if rt.feature == unlocked {
				continue
			}
			rec := p.do(rt.method, rt.url, rt.body)
			if rec.Code != http.StatusPaymentRequired {
				t.Errorf("%s %s = %d without the pack", rt.method, rt.url, rec.Code)
				continue
			}
			var out map[string]any
			_ = json.Unmarshal(rec.Body.Bytes(), &out)
			if out["feature"] != rt.feature || out["buyUrl"] != license.BuyURL || out["error"] == "" {
				t.Errorf("%s %s 402 body %v", rt.method, rt.url, out)
			}
		}
	}
	check("")
	// A pack that is not theirs does not open these.
	p.unlock(t, license.FeatureMusic)
	check("music")
	if p.r.Called("operations/list") != 0 {
		t.Error("a locked route reached the storage")
	}
}

func TestInspectorEndpoints(t *testing.T) {
	p := newPacksRig(t)
	p.unlock(t, license.FeatureInspector)
	p.r.Put("movies/big.mkv", make([]byte, 5000), tm, "")
	p.r.Put("docs/a.txt", make([]byte, 300), tm, "")

	for _, bad := range []string{`{}`, `{"fs":"r:","path":"../x"}`, `{"fs":"r:","extra":1}`, `nope`} {
		if rec := p.do("POST", "/api/inspector/scan", bad); rec.Code != http.StatusBadRequest {
			t.Errorf("scan %s = %d", bad, rec.Code)
		}
	}
	if rec := p.do("GET", "/api/inspector/level", ""); rec.Code != http.StatusNotFound {
		t.Errorf("level before scan = %d", rec.Code)
	}
	if rec := p.do("POST", "/api/inspector/delete", `{"items":[{"path":"docs","isDir":true}]}`); rec.Code != http.StatusBadRequest {
		t.Errorf("delete before scan = %d", rec.Code)
	}
	if rec := p.do("POST", "/api/inspector/scan", `{"fs":"r:","path":""}`); rec.Code != http.StatusOK {
		t.Fatalf("scan = %d %s", rec.Code, rec.Body)
	}
	p.d.insp.Wait()
	var st struct {
		Done  bool
		Bytes int64
	}
	_ = json.Unmarshal(p.do("GET", "/api/inspector/state", "").Body.Bytes(), &st)
	if !st.Done || st.Bytes != 5300 {
		t.Fatalf("state %+v", st)
	}
	var lv struct {
		Bytes int64
		Rows  []struct {
			Name string
			Path string
		}
	}
	rec := p.do("GET", "/api/inspector/level?limit=5000", "")
	_ = json.Unmarshal(rec.Body.Bytes(), &lv)
	if rec.Code != 200 || lv.Bytes != 5300 || lv.Rows[0].Name != "movies" {
		t.Fatalf("level %d %s", rec.Code, rec.Body)
	}
	if rec := p.do("POST", "/api/inspector/stop", ""); rec.Code != 200 {
		t.Errorf("stop = %d", rec.Code)
	}

	for _, bad := range []string{`{"items":[]}`, `{"items":[{"path":""}]}`, `{"items":[{"path":"../etc","isDir":true}]}`, `{"items":[{"path":"a/../../b"}]}`, `{"items":[{"path":"x"}],"z":1}`} {
		if rec := p.do("POST", "/api/inspector/delete", bad); rec.Code != http.StatusBadRequest {
			t.Errorf("delete %s = %d", bad, rec.Code)
		}
	}
	if !p.r.Has("docs/a.txt") || !p.r.Has("movies/big.mkv") {
		t.Fatal("a refused delete removed files")
	}
	rec = p.do("POST", "/api/inspector/delete", `{"items":[{"path":"movies","isDir":true},{"path":"docs/a.txt"}]}`)
	var freed map[string]int64
	_ = json.Unmarshal(rec.Body.Bytes(), &freed)
	if rec.Code != 200 || freed["freed"] != 5300 || p.r.Has("movies/big.mkv") || p.r.Has("docs/a.txt") {
		t.Fatalf("delete %d %s", rec.Code, rec.Body)
	}
	if rec := p.do("POST", "/api/inspector/delete", `{"items":[{"path":"docs/ghost.txt"}]}`); rec.Code != http.StatusBadGateway {
		t.Errorf("storage failure = %d", rec.Code)
	}
}

func TestDoppelEndpoints(t *testing.T) {
	t.Setenv("ESL_HOME", t.TempDir())
	p := newPacksRig(t)
	p.unlock(t, license.FeatureDoppel)
	p.r.Put("a/1.bin", []byte("dup-dup"), tm, "h")
	p.r.Put("a/2.bin", []byte("dup-dup"), tm.Add(time.Hour), "h")
	p.r.Put("a/3.bin", []byte("solo"), tm, "s")

	for _, bad := range []string{`{}`, `{"fs":"r:","path":"../x"}`, `{`} {
		if rec := p.do("POST", "/api/doppel/scan", bad); rec.Code != http.StatusBadRequest {
			t.Errorf("scan %s = %d", bad, rec.Code)
		}
	}
	if rec := p.do("POST", "/api/doppel/scan", `{"fs":"r:","visual":true}`); rec.Code != 200 {
		t.Fatalf("scan %d %s", rec.Code, rec.Body)
	}
	p.d.dop.Wait()
	var res struct {
		State struct {
			Done   bool
			Groups int
			Wasted int64
		}
		Groups []struct {
			Kind  string
			Files []struct {
				Path string
				Keep bool
			}
		}
	}
	rec := p.do("GET", "/api/doppel/groups?keep=newest", "")
	_ = json.Unmarshal(rec.Body.Bytes(), &res)
	if rec.Code != 200 || !res.State.Done || len(res.Groups) != 1 || res.Groups[0].Kind != "exact" || res.State.Wasted != 7 {
		t.Fatalf("groups %d %s", rec.Code, rec.Body)
	}
	for _, f := range res.Groups[0].Files {
		if f.Keep != (f.Path == "a/2.bin") {
			t.Errorf("newest rule kept %+v", f)
		}
	}
	if rec := p.do("GET", "/api/doppel/groups?keep=bogus", ""); rec.Code != http.StatusBadRequest {
		t.Errorf("bad rule = %d", rec.Code)
	}
	if rec := p.do("GET", "/api/doppel/state", ""); rec.Code != 200 {
		t.Errorf("state = %d", rec.Code)
	}
	if rec := p.do("POST", "/api/doppel/stop", ""); rec.Code != 200 {
		t.Errorf("stop = %d", rec.Code)
	}

	for body, want := range map[string]int{
		`{"paths":[]}`:                      http.StatusConflict,
		`{"paths":["a/3.bin"]}`:             http.StatusConflict, // not a duplicate
		`{"paths":["a/1.bin","a/2.bin"]}`:   http.StatusConflict, // every copy
		`{"paths":["a/1.bin"],"unknown":1}`: http.StatusBadRequest,
	} {
		if rec := p.do("POST", "/api/doppel/delete", body); rec.Code != want {
			t.Errorf("delete %s = %d, want %d", body, rec.Code, want)
		}
	}
	if !p.r.Has("a/1.bin") || !p.r.Has("a/2.bin") || !p.r.Has("a/3.bin") {
		t.Fatal("a refused delete removed files")
	}
	rec = p.do("POST", "/api/doppel/delete", `{"paths":["a/1.bin"]}`)
	if rec.Code != 200 || p.r.Has("a/1.bin") || !p.r.Has("a/2.bin") || !strings.Contains(rec.Body.String(), `"freed": 7`) {
		t.Fatalf("delete %d %s", rec.Code, rec.Body)
	}
}

func TestOnePackOpensOnlyItsOwnRoutes(t *testing.T) {
	p := newPacksRig(t)
	p.unlock(t, license.FeatureMusic)
	if rec := p.do("GET", "/api/music/artists", ""); rec.Code != 200 {
		t.Fatalf("music = %d", rec.Code)
	}
	for _, u := range []string{"/api/photos/timeline", "/api/theater/shelf", "/api/doppel/state", "/api/inspector/state"} {
		if rec := p.do("GET", u, ""); rec.Code != http.StatusPaymentRequired {
			t.Errorf("%s = %d with only Music", u, rec.Code)
		}
	}
}

func (p *packsRig) scanLib(t *testing.T, kind string) {
	t.Helper()
	if rec := p.do("POST", "/api/"+kind+"/scan", `{"fs":"r:"}`); rec.Code != 200 {
		t.Fatalf("scan %s = %d %s", kind, rec.Code, rec.Body)
	}
	p.d.libs.get(kind).Wait()
	if s := p.d.libs.get(kind).State(); !s.Done {
		t.Fatalf("%s scan %+v", kind, s)
	}
}

func TestPhotosRoutes(t *testing.T) {
	p := newPacksRig(t)
	p.unlock(t, license.FeaturePhotos)
	p.r.Put("Pics/2024/03/a.png", encodePNG(), tm, "")
	p.r.Put("Pics/2024/03/b.mp4", []byte("video-bytes"), tm, "")
	p.r.Put("secret/passwords.txt", []byte("hunter2"), tm, "")
	p.scanLib(t, "photos")

	var tl []struct{ Year, Count int }
	_ = json.Unmarshal(p.do("GET", "/api/photos/timeline", "").Body.Bytes(), &tl)
	if len(tl) != 1 || tl[0].Year != 2024 || tl[0].Count != 2 {
		t.Fatalf("timeline %+v", tl)
	}
	if rec := p.do("GET", "/api/photos/month?year=2024&month=3", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "a.png") {
		t.Errorf("month %d %s", rec.Code, rec.Body)
	}
	for _, u := range []string{"/api/photos/month", "/api/photos/month?year=2024&month=13", "/api/photos/month?year=x"} {
		if rec := p.do("GET", u, ""); rec.Code != http.StatusBadRequest {
			t.Errorf("%s = %d", u, rec.Code)
		}
	}
	if rec := p.do("GET", "/api/photos/albums", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "Pics/2024/03") {
		t.Errorf("albums %s", rec.Body)
	}
	if rec := p.do("GET", "/api/photos/folder?path=Pics/2024/03", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "b.mp4") {
		t.Errorf("folder %s", rec.Body)
	}

	rec := p.do("GET", "/api/photos/thumb?path=Pics/2024/03/a.png&size=64", "")
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "image/jpeg" || rec.Body.Len() == 0 {
		t.Fatalf("thumb %d", rec.Code)
	}
	if rec := p.do("GET", "/api/photos/thumb?path=Pics/2024/03/b.mp4", ""); rec.Code != http.StatusNotFound {
		t.Errorf("video thumb = %d", rec.Code)
	}
	// The index is the allow-list: nothing outside it can be read.
	for _, u := range []string{"/api/photos/stream?path=secret/passwords.txt", "/api/photos/stream?path=../../etc/passwd", "/api/photos/thumb?path=secret/passwords.txt", "/api/photos/stream"} {
		if rec := p.do("GET", u, ""); rec.Code != http.StatusNotFound || strings.Contains(rec.Body.String(), "hunter2") {
			t.Errorf("%s = %d", u, rec.Code)
		}
	}
	rec = p.do("GET", "/api/photos/stream?path=Pics/2024/03/b.mp4", "")
	if rec.Code != 200 || rec.Body.String() != "video-bytes" || rec.Header().Get("Content-Type") != "video/mp4" || rec.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("stream %d %q %v", rec.Code, rec.Body, rec.Header())
	}
	if rec := p.do("GET", "/api/photos/state", ""); rec.Code != 200 {
		t.Error("state")
	}
	if rec := p.do("POST", "/api/photos/stop", ""); rec.Code != 200 {
		t.Error("stop")
	}
	if rec := p.do("POST", "/api/photos/scan", `{"fs":"r:","path":"../x"}`); rec.Code != http.StatusBadRequest {
		t.Errorf("bad scan path = %d", rec.Code)
	}
}

func TestMusicRoutesAndRangeSeeking(t *testing.T) {
	p := newPacksRig(t)
	p.unlock(t, license.FeatureMusic)
	p.r.Put("Music/Band/Album/01 - Intro.mp3", []byte("0123456789"), tm, "")
	p.r.Put("Music/Band/Album/02 - Song.flac", []byte("abc"), tm, "")
	p.scanLib(t, "music")

	if rec := p.do("GET", "/api/music/artists", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), `"Band"`) {
		t.Errorf("artists %s", rec.Body)
	}
	if rec := p.do("GET", "/api/music/tracks?artist=Band&album=Album", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "Intro") {
		t.Errorf("tracks %s", rec.Body)
	}
	if rec := p.do("GET", "/api/music/tracks", ""); rec.Code != http.StatusBadRequest {
		t.Errorf("tracks without artist = %d", rec.Code)
	}
	if rec := p.do("GET", "/api/music/search?q=song", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "Song") {
		t.Errorf("search %s", rec.Body)
	}

	// A player seeks with Range; the daemon answers 206 with just those bytes.
	req := httptest.NewRequest("GET", "/api/music/stream?path="+url.QueryEscape("Music/Band/Album/01 - Intro.mp3"), nil)
	req.Header.Set("Range", "bytes=3-6")
	rec := httptest.NewRecorder()
	p.mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusPartialContent || rec.Body.String() != "3456" || rec.Header().Get("Content-Type") != "audio/mpeg" {
		t.Fatalf("range %d %q %v", rec.Code, rec.Body, rec.Header())
	}
	if rec := p.do("GET", "/api/music/thumb?path=x", ""); rec.Code == 200 {
		t.Error("music has no thumbnail route")
	}

	if rec := p.do("PUT", "/api/music/playlists", `{"name":"","paths":[]}`); rec.Code != http.StatusBadRequest {
		t.Errorf("blank playlist = %d", rec.Code)
	}
	if rec := p.do("PUT", "/api/music/playlists", `{"name":"Mix","paths":["Music/Band/Album/02 - Song.flac"],"x":1}`); rec.Code != http.StatusBadRequest {
		t.Errorf("unknown field = %d", rec.Code)
	}
	if rec := p.do("PUT", "/api/music/playlists", `{"name":"Mix","paths":["Music/Band/Album/02 - Song.flac","/etc/passwd"]}`); rec.Code != 200 || !strings.Contains(rec.Body.String(), "Song.flac") || strings.Contains(rec.Body.String(), "passwd") {
		t.Errorf("save playlist %s", rec.Body)
	}
	if rec := p.do("GET", "/api/music/playlists", ""); !strings.Contains(rec.Body.String(), "Mix") {
		t.Error("list playlists")
	}
	if rec := p.do("DELETE", "/api/music/playlists?name=Nope", ""); rec.Code != http.StatusNotFound {
		t.Errorf("delete missing = %d", rec.Code)
	}
	if rec := p.do("DELETE", "/api/music/playlists?name=Mix", ""); rec.Code != 200 || strings.Contains(rec.Body.String(), "Mix") {
		t.Errorf("delete %s", rec.Body)
	}
}

func TestTheaterRoutes(t *testing.T) {
	p := newPacksRig(t)
	p.unlock(t, license.FeatureTheater)
	p.r.Put("Movies/Film (2020)/Film (2020).mkv", []byte("movie"), tm, "")
	p.r.Put("Movies/Film (2020)/poster.png", encodePNG(), tm, "")
	p.r.Put("TV/Show/Season 1/Show S01E01 Pilot.mp4", []byte("ep"), tm, "")
	p.scanLib(t, "theater")

	var sh struct {
		Movies []struct{ Path, Title, Poster string }
		Shows  []struct{ Name string }
	}
	_ = json.Unmarshal(p.do("GET", "/api/theater/shelf", "").Body.Bytes(), &sh)
	if len(sh.Movies) != 1 || sh.Movies[0].Title != "Film" || len(sh.Shows) != 1 || sh.Shows[0].Name != "Show" {
		t.Fatalf("shelf %+v", sh)
	}
	if rec := p.do("GET", "/api/theater/thumb?path="+url.QueryEscape(sh.Movies[0].Poster), ""); rec.Code != 200 {
		t.Errorf("poster = %d %s", rec.Code, rec.Body)
	}
	if rec := p.do("GET", "/api/theater/thumb?path="+url.QueryEscape("Movies/Film (2020)/other.png"), ""); rec.Code != http.StatusNotFound {
		t.Errorf("non-poster = %d", rec.Code)
	}
	if rec := p.do("GET", "/api/theater/stream?path="+url.QueryEscape("Movies/Film (2020)/Film (2020).mkv"), ""); rec.Code != 200 || rec.Header().Get("Content-Type") != "video/x-matroska" {
		t.Errorf("stream %d %v", rec.Code, rec.Header())
	}
	for body, want := range map[string]int{
		`{"path":"nope.mkv","position":5,"duration":10}`:                             http.StatusBadRequest,
		`{"path":"Movies/Film (2020)/Film (2020).mkv","position":-1,"duration":1}`:   http.StatusBadRequest,
		`{"path":"x","bogus":1}`:                                                     http.StatusBadRequest,
		`{"path":"Movies/Film (2020)/Film (2020).mkv","position":60,"duration":600}`: 200,
	} {
		if rec := p.do("POST", "/api/theater/progress", body); rec.Code != want {
			t.Errorf("progress %s = %d, want %d", body, rec.Code, want)
		}
	}
	if rec := p.do("GET", "/api/theater/shelf", ""); !strings.Contains(rec.Body.String(), `"continue": [`) || !strings.Contains(rec.Body.String(), `"position": 60`) {
		t.Errorf("continue watching missing: %s", rec.Body)
	}
}

func TestTheaterSubtitlesSearchAndMusicHistoryRoutes(t *testing.T) {
	p := newPacksRig(t)
	p.unlock(t, license.FeatureTheater, license.FeatureMusic)
	film := "Movies/Film (2020)/Film (2020).mkv"
	p.r.Put(film, []byte("movie"), tm, "")
	p.r.Put("Movies/Film (2020)/Film (2020).en.srt", []byte("1\r\n00:00:01,500 --> 00:00:02,000\r\nHello\r\n"), tm, "")
	p.r.Put("Movies/Film (2020)/secret.srt", []byte("not beside a video"), tm, "")
	p.r.Put("Music/Band/Album/01 - Intro.mp3", []byte("0123456789"), tm, "")
	p.scanLib(t, "theater")
	p.scanLib(t, "music")

	rec := p.do("GET", "/api/theater/subtitle?n=0&path="+url.QueryEscape(film), "")
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "text/vtt; charset=utf-8" || !strings.HasPrefix(rec.Body.String(), "WEBVTT") || !strings.Contains(rec.Body.String(), "00:00:01.500 --> 00:00:02.000") {
		t.Fatalf("subtitle %d %v %q", rec.Code, rec.Header(), rec.Body)
	}
	for _, u := range []string{
		"/api/theater/subtitle?n=1&path=" + url.QueryEscape(film),                            // past the list
		"/api/theater/subtitle?n=0&path=" + url.QueryEscape("Movies/Film (2020)/secret.srt"), // not a video in the index
		"/api/theater/subtitle?n=0&path=" + url.QueryEscape("../etc/passwd"),
	} {
		if rec := p.do("GET", u, ""); rec.Code != http.StatusNotFound {
			t.Errorf("%s = %d", u, rec.Code)
		}
	}
	if rec := p.do("GET", "/api/theater/shelf", ""); !strings.Contains(rec.Body.String(), `"English"`) {
		t.Errorf("the shelf should list subtitle tracks: %s", rec.Body)
	}
	if rec := p.do("GET", "/api/theater/search?q=FILM", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "Film (2020).mkv") {
		t.Errorf("search %s", rec.Body)
	}
	if rec := p.do("GET", "/api/theater/search?q=zzz", ""); strings.TrimSpace(rec.Body.String()) != "[]" {
		t.Errorf("no match = %s", rec.Body)
	}

	song := "Music/Band/Album/01 - Intro.mp3"
	if rec := p.do("POST", "/api/music/played", `{"path":"`+song+`"}`); rec.Code != 200 {
		t.Fatalf("played %d %s", rec.Code, rec.Body)
	}
	if rec := p.do("POST", "/api/music/played", `{"path":"Music/nope.mp3"}`); rec.Code != http.StatusBadRequest {
		t.Errorf("unknown track = %d", rec.Code)
	}
	if rec := p.do("GET", "/api/music/history", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "Intro") || !strings.Contains(rec.Body.String(), `"plays": 1`) {
		t.Errorf("history %s", rec.Body)
	}
}

func encodePNG() []byte {
	var b bytes.Buffer
	im := image.NewRGBA(image.Rect(0, 0, 300, 200))
	for i := range im.Pix {
		im.Pix[i] = uint8(i * 7)
	}
	_ = png.Encode(&b, im)
	return b.Bytes()
}
