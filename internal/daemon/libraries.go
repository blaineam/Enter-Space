package daemon

import (
	"io"
	"mime"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/packs"
	"github.com/blaineam/enter-space-light/internal/paths"
)

// The paid libraries (Photos, Music, Theater). Each indexes one storage folder
// and only ever serves files the index found, so no route can be pointed at an
// arbitrary path on someone's storage.

type libraries struct {
	mu     sync.Mutex
	dir    string // "" = under the state folder
	byKind map[string]*packs.Library
	thumbs packs.Thumbs
}

func (ls *libraries) get(kind string) *packs.Library {
	ls.mu.Lock()
	defer ls.mu.Unlock()
	if ls.byKind == nil {
		ls.byKind = map[string]*packs.Library{}
	}
	if l := ls.byKind[kind]; l != nil {
		return l
	}
	dir := ls.dir
	if dir == "" {
		dir = filepath.Join(paths.StateDir(), "libraries")
	}
	if ls.thumbs.Dir == "" {
		ls.thumbs.Dir = filepath.Join(dir, "thumbs")
	}
	l := packs.OpenLibrary(kind, dir)
	ls.byKind[kind] = l
	return l
}

func (ls *libraries) stopAll() {
	ls.mu.Lock()
	defer ls.mu.Unlock()
	for _, l := range ls.byKind {
		l.Stop()
	}
}

func (d *Daemon) opener() (packs.Opener, bool) {
	o, ok := d.rc.(packs.Opener)
	return o, ok
}

func (d *Daemon) libScan(kind string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		fsName, dir, _, ok := scanTarget(w, r)
		if !ok {
			return
		}
		l := d.libs.get(kind)
		o, _ := d.opener()
		l.Start(d.rc, o, fsName, dir)
		writeJSON(w, l.State())
	}
}

func (d *Daemon) libState(kind string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) { writeJSON(w, d.libs.get(kind).State()) }
}

func (d *Daemon) libStop(kind string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) {
		l := d.libs.get(kind)
		l.Stop()
		writeJSON(w, l.State())
	}
}

var mediaTypes = map[string]string{
	".mkv": "video/x-matroska", ".mp4": "video/mp4", ".m4v": "video/mp4", ".mov": "video/quicktime", ".webm": "video/webm",
	".avi": "video/x-msvideo", ".mp3": "audio/mpeg", ".m4a": "audio/mp4", ".aac": "audio/aac", ".flac": "audio/flac",
	".ogg": "audio/ogg", ".oga": "audio/ogg", ".opus": "audio/ogg", ".wav": "audio/wav", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
	".png": "image/png", ".gif": "image/gif", ".webp": "image/webp",
}

func contentType(name string) string {
	e := strings.ToLower(filepath.Ext(name))
	if t := mediaTypes[e]; t != "" {
		return t
	}
	if t := mime.TypeByExtension(e); t != "" {
		return t
	}
	return "application/octet-stream"
}

// libStream serves an indexed file with Range support, so a player can seek.
func (d *Daemon) libStream(kind string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		l := d.libs.get(kind)
		it, ok := l.Lookup(r.URL.Query().Get("path"))
		o, haveOpen := d.opener()
		if !ok || !haveOpen {
			httpErr(w, http.StatusNotFound, "not in the library")
			return
		}
		fsName, _ := l.Root()
		rf := packs.NewRangeFile(r.Context(), o, fsName, it.Path, it.Size)
		defer func() { _ = rf.Close() }()
		w.Header().Set("Content-Type", contentType(it.Name))
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cache-Control", "private, max-age=3600")
		http.ServeContent(w, r, it.Name, it.ModTime, rf)
	}
}

// libThumb serves a small JPEG of an indexed picture (or a theater poster).
func (d *Daemon) libThumb(kind string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		l := d.libs.get(kind)
		p := r.URL.Query().Get("path")
		it, ok := l.Lookup(p)
		if !ok && l.IsPoster(p) {
			ok = true
			it = packs.Item{Path: strings.Trim(p, "/")}
			// A poster's size and time are not indexed; the cache is keyed by path.
		}
		o, haveOpen := d.opener()
		if !ok || !haveOpen || it.Video {
			httpErr(w, http.StatusNotFound, "no preview")
			return
		}
		side, _ := strconv.Atoi(r.URL.Query().Get("size"))
		fsName, _ := l.Root()
		b, err := d.libs.thumbs.Get(r.Context(), o, fsName, it.Path, it.Size, it.ModTime.Unix(), side)
		if err != nil {
			httpErr(w, http.StatusUnprocessableEntity, "no preview: "+err.Error())
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		w.Header().Set("Cache-Control", "private, max-age=86400")
		_, _ = w.Write(b)
	}
}

// ---- Photos ----

func (d *Daemon) photosTimeline(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.libs.get(packs.KindPhotos).Timeline())
}

func (d *Daemon) photosMonth(w http.ResponseWriter, r *http.Request) {
	y, err := strconv.Atoi(r.URL.Query().Get("year"))
	m, _ := strconv.Atoi(r.URL.Query().Get("month"))
	if err != nil || y < 1 || m < 0 || m > 12 {
		httpErr(w, http.StatusBadRequest, "year and month are required")
		return
	}
	writeJSON(w, d.libs.get(packs.KindPhotos).Month(y, m))
}

func (d *Daemon) photosAlbums(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.libs.get(packs.KindPhotos).Albums())
}

func (d *Daemon) photosFolder(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, d.libs.get(packs.KindPhotos).FolderItems(strings.Trim(r.URL.Query().Get("path"), "/")))
}

// ---- Music ----

func (d *Daemon) musicArtists(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.libs.get(packs.KindMusic).Artists())
}

func (d *Daemon) musicTracks(w http.ResponseWriter, r *http.Request) {
	a := r.URL.Query().Get("artist")
	if a == "" {
		httpErr(w, http.StatusBadRequest, "artist is required")
		return
	}
	writeJSON(w, d.libs.get(packs.KindMusic).Tracks(a, r.URL.Query().Get("album")))
}

func (d *Daemon) musicSearch(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, d.libs.get(packs.KindMusic).Search(r.URL.Query().Get("q"), 200))
}

func (d *Daemon) musicPlaylists(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.libs.get(packs.KindMusic).Playlists())
}

func (d *Daemon) musicSavePlaylist(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name  string   `json:"name"`
		Paths []string `json:"paths"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	l := d.libs.get(packs.KindMusic)
	if err := l.SavePlaylist(body.Name, body.Paths); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, l.Playlists())
}

func (d *Daemon) musicDeletePlaylist(w http.ResponseWriter, r *http.Request) {
	l := d.libs.get(packs.KindMusic)
	if !l.DeletePlaylist(r.URL.Query().Get("name")) {
		httpErr(w, http.StatusNotFound, "no such playlist")
		return
	}
	writeJSON(w, l.Playlists())
}

// ---- Theater ----

func (d *Daemon) theaterShelf(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.libs.get(packs.KindTheater).Theater())
}

func (d *Daemon) theaterProgress(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Path     string  `json:"path"`
		Position float64 `json:"position"`
		Duration float64 `json:"duration"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := d.libs.get(packs.KindTheater).SetProgress(body.Path, body.Position, body.Duration); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, map[string]bool{"ok": true})
}

func (d *Daemon) theaterSearch(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, d.libs.get(packs.KindTheater).Search(r.URL.Query().Get("q"), 100))
}

// theaterSubtitle serves a sidecar subtitle beside an indexed video as WebVTT.
// Only subtitle files the scan found are reachable (video path + index).
func (d *Daemon) theaterSubtitle(w http.ResponseWriter, r *http.Request) {
	n, _ := strconv.Atoi(r.URL.Query().Get("n"))
	sub, ok := d.libs.get(packs.KindTheater).Subtitle(r.URL.Query().Get("path"), n)
	o, haveOpen := d.opener()
	fsName, _ := d.libs.get(packs.KindTheater).Root()
	if !ok || !haveOpen {
		http.NotFound(w, r)
		return
	}
	rc, _, err := o.Open(r.Context(), fsName, sub.Path, 0, 2<<20)
	if err != nil {
		httpErr(w, http.StatusBadGateway, "could not read the subtitles")
		return
	}
	defer rc.Close()
	raw, err := io.ReadAll(io.LimitReader(rc, 2<<20))
	if err != nil {
		httpErr(w, http.StatusBadGateway, "could not read the subtitles")
		return
	}
	w.Header().Set("Content-Type", "text/vtt; charset=utf-8")
	w.Header().Set("Cache-Control", "private, max-age=300")
	_, _ = w.Write([]byte(packs.ToVTT(raw)))
}

func (d *Daemon) musicPlayed(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Path string `json:"path"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := d.libs.get(packs.KindMusic).RecordPlay(body.Path); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, map[string]bool{"ok": true})
}

func (d *Daemon) musicHistory(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.libs.get(packs.KindMusic).History(100))
}

func (d *Daemon) registerLibraries(api *http.ServeMux) {
	kinds := []struct {
		kind string
		f    license.Feature
	}{{packs.KindPhotos, license.FeaturePhotos}, {packs.KindMusic, license.FeatureMusic}, {packs.KindTheater, license.FeatureTheater}}
	for _, k := range kinds {
		pre := "/api/" + k.kind
		api.HandleFunc("POST "+pre+"/scan", d.requires(k.f, d.libScan(k.kind)))
		api.HandleFunc("GET "+pre+"/state", d.requires(k.f, d.libState(k.kind)))
		api.HandleFunc("POST "+pre+"/stop", d.requires(k.f, d.libStop(k.kind)))
		api.HandleFunc("GET "+pre+"/stream", d.requires(k.f, d.libStream(k.kind)))
		if k.kind != packs.KindMusic {
			api.HandleFunc("GET "+pre+"/thumb", d.requires(k.f, d.libThumb(k.kind)))
		}
	}
	api.HandleFunc("GET /api/photos/timeline", d.requires(license.FeaturePhotos, d.photosTimeline))
	api.HandleFunc("GET /api/photos/month", d.requires(license.FeaturePhotos, d.photosMonth))
	api.HandleFunc("GET /api/photos/albums", d.requires(license.FeaturePhotos, d.photosAlbums))
	api.HandleFunc("GET /api/photos/folder", d.requires(license.FeaturePhotos, d.photosFolder))

	api.HandleFunc("GET /api/music/artists", d.requires(license.FeatureMusic, d.musicArtists))
	api.HandleFunc("GET /api/music/tracks", d.requires(license.FeatureMusic, d.musicTracks))
	api.HandleFunc("GET /api/music/search", d.requires(license.FeatureMusic, d.musicSearch))
	api.HandleFunc("POST /api/music/played", d.requires(license.FeatureMusic, d.musicPlayed))
	api.HandleFunc("GET /api/music/history", d.requires(license.FeatureMusic, d.musicHistory))
	api.HandleFunc("GET /api/music/playlists", d.requires(license.FeatureMusic, d.musicPlaylists))
	api.HandleFunc("PUT /api/music/playlists", d.requires(license.FeatureMusic, d.musicSavePlaylist))
	api.HandleFunc("DELETE /api/music/playlists", d.requires(license.FeatureMusic, d.musicDeletePlaylist))

	api.HandleFunc("GET /api/theater/shelf", d.requires(license.FeatureTheater, d.theaterShelf))
	api.HandleFunc("GET /api/theater/search", d.requires(license.FeatureTheater, d.theaterSearch))
	api.HandleFunc("GET /api/theater/subtitle", d.requires(license.FeatureTheater, d.theaterSubtitle))
	api.HandleFunc("POST /api/theater/progress", d.requires(license.FeatureTheater, d.theaterProgress))
}
