package packs

import (
	"context"
	"encoding/json"
	"encoding/xml"
	"errors"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/blaineam/enter-space-light/internal/rcl"
)

// Library kinds, one per paid library.
const (
	KindPhotos  = "photos"
	KindMusic   = "music"
	KindTheater = "theater"
)

// Item is one indexed media file. Which fields are filled depends on the kind.
type Item struct {
	Path    string    `json:"path"`
	Name    string    `json:"name"`
	Size    int64     `json:"size"`
	ModTime time.Time `json:"modTime"`
	Video   bool      `json:"video,omitempty"` // photos library: a video, not a picture
	Date    time.Time `json:"date,omitempty"`  // photos: when it was taken (from the name or folders, else modified)
	Folder  string    `json:"folder,omitempty"`

	Artist string `json:"artist,omitempty"` // music
	Album  string `json:"album,omitempty"`
	Title  string `json:"title,omitempty"` // music track or movie/episode title
	Track  int    `json:"track,omitempty"`

	Show    string `json:"show,omitempty"` // theater
	Season  int    `json:"season,omitempty"`
	Episode int    `json:"episode,omitempty"`
	Year    int    `json:"year,omitempty"`
	Plot    string `json:"plot,omitempty"`
	Poster  string `json:"poster,omitempty"` // path of a picture beside the video
	Subs    []Sub  `json:"subs,omitempty"`   // subtitle files beside the video

	Tagged bool `json:"tagged,omitempty"` // music: embedded tags were read (or there were none to read)
}

// Play is one listen in the music history.
type Play struct {
	Path string    `json:"path"`
	At   time.Time `json:"at"`
}

// Playlist is a named list of music paths.
type Playlist struct {
	Name  string   `json:"name"`
	Paths []string `json:"paths"`
}

// Progress is how far someone got in a video.
type Progress struct {
	Position float64   `json:"position"`
	Duration float64   `json:"duration"`
	At       time.Time `json:"at"`
}

// LibraryState is what the UI polls during a scan.
type LibraryState struct {
	Kind    string    `json:"kind"`
	FS      string    `json:"fs"`
	Path    string    `json:"path"`
	Running bool      `json:"running"`
	Done    bool      `json:"done"`
	Seen    int       `json:"seen"`
	Items   int       `json:"items"`
	Current string    `json:"current"`
	Skipped int       `json:"skipped"`
	Error   string    `json:"error,omitempty"`
	Scanned time.Time `json:"scanned,omitempty"`
}

type libFile struct {
	FS        string              `json:"fs"`
	Path      string              `json:"path"`
	Scanned   time.Time           `json:"scanned"`
	Items     []Item              `json:"items"`
	Playlists []Playlist          `json:"playlists,omitempty"`
	Progress  map[string]Progress `json:"progress,omitempty"`
	Plays     []Play              `json:"plays,omitempty"` // music play history, newest last
}

// Library indexes one kind of media under one storage folder and remembers it
// between runs. The zero value is not usable; use OpenLibrary.
type Library struct {
	Kind string
	file string
	job  Job
	mu   sync.Mutex
	st   LibraryState
	d    libFile
	idx  map[string]int
	pos  map[string]bool // poster pictures beside theater videos
}

// OpenLibrary loads the saved index for kind from dir, or starts empty.
func OpenLibrary(kind, dir string) *Library {
	l := &Library{Kind: kind, file: filepath.Join(dir, "library-"+kind+".json")}
	if b, err := os.ReadFile(l.file); err == nil {
		_ = json.Unmarshal(b, &l.d)
	}
	l.reindex()
	l.st = LibraryState{Kind: kind, FS: l.d.FS, Path: l.d.Path, Items: len(l.d.Items), Done: !l.d.Scanned.IsZero(), Scanned: l.d.Scanned}
	return l
}

func (l *Library) reindex() {
	l.idx = make(map[string]int, len(l.d.Items))
	l.pos = map[string]bool{}
	for i, it := range l.d.Items {
		l.idx[it.Path] = i
		if it.Poster != "" {
			l.pos[it.Poster] = true
		}
	}
}

func (l *Library) save() {
	if l.file == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(l.file), 0o700)
	b, err := json.Marshal(l.d)
	if err != nil {
		return
	}
	tmp := l.file + ".tmp"
	if os.WriteFile(tmp, b, 0o600) == nil {
		_ = os.Rename(tmp, l.file)
	}
}

// State returns scan progress and what is indexed.
func (l *Library) State() LibraryState { l.mu.Lock(); defer l.mu.Unlock(); return l.st }

// Stop cancels a scan; Wait blocks until it ends (tests).
func (l *Library) Stop() { l.job.Stop() }
func (l *Library) Wait() { l.job.Wait() }

// Root returns the indexed fs and folder.
func (l *Library) Root() (fsName, dir string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.d.FS, l.d.Path
}

// Lookup returns an indexed item. Streams and thumbnails only ever serve these,
// so the daemon cannot be asked to read anything the scan did not find.
func (l *Library) Lookup(p string) (Item, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	i, ok := l.idx[strings.Trim(p, "/")]
	if !ok {
		return Item{}, false
	}
	return l.d.Items[i], true
}

// IsPoster reports whether p is a poster picture found beside indexed videos.
func (l *Library) IsPoster(p string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.pos[strings.Trim(p, "/")]
}

// Start scans fsName:dir, replacing the index when it finishes. open (optional)
// lets the theater scan read .nfo files.
func (l *Library) Start(c rcl.Caller, open Opener, fsName, dir string) {
	dir = strings.Trim(dir, "/")
	l.job.Stop()
	l.mu.Lock()
	l.st = LibraryState{Kind: l.Kind, FS: fsName, Path: dir, Running: true, Items: l.st.Items}
	l.mu.Unlock()
	l.job.Start(func(ctx context.Context) {
		items, err := l.scan(ctx, c, open, fsName, dir)
		l.mu.Lock()
		defer l.mu.Unlock()
		l.st.Running, l.st.Current = false, ""
		if err != nil {
			l.st.Error = err.Error()
			if ctx.Err() != nil {
				l.st.Error = "stopped"
			}
			return
		}
		l.d.FS, l.d.Path, l.d.Scanned, l.d.Items = fsName, dir, time.Now(), items
		l.reindex()
		l.st.Done, l.st.Items, l.st.Scanned = true, len(items), l.d.Scanned
		l.save()
	})
}

var (
	photoExt = set("jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "dng", "cr2", "nef", "arw")
	videoExt = set("mp4", "m4v", "mov", "mkv", "avi", "webm", "wmv", "mpg", "mpeg", "ts", "m2ts")
	audioExt = set("mp3", "m4a", "aac", "flac", "ogg", "oga", "opus", "wav", "wma", "aiff", "aif", "alac")
	posters  = []string{"poster", "folder", "cover", "movie", "thumb"}
)

func set(v ...string) map[string]bool {
	m := map[string]bool{}
	for _, s := range v {
		m[s] = true
	}
	return m
}

func ext(name string) string { return strings.ToLower(strings.TrimPrefix(path.Ext(name), ".")) }

func (l *Library) scan(ctx context.Context, c rcl.Caller, open Opener, fsName, dir string) ([]Item, error) {
	var items []Item
	seen := 0
	dirPoster := map[string]string{} // folder -> poster picture
	dirNFO := map[string]string{}
	err := Walk(ctx, c, fsName, dir, false, func(cur string, entries []Entry) error {
		names := map[string]string{} // lower name -> real name
		for _, e := range entries {
			if !e.IsDir {
				names[strings.ToLower(e.Name)] = e.Name
			}
		}
		for _, e := range entries {
			if e.IsDir {
				continue
			}
			seen++
			x := ext(e.Name)
			it := Item{Path: e.Path, Name: e.Name, Size: e.Size, ModTime: e.ModTime, Folder: cur}
			switch l.Kind {
			case KindPhotos:
				switch {
				case photoExt[x]:
				case videoExt[x]:
					it.Video = true
				default:
					continue
				}
				it.Date = PathDate(e.Path, e.ModTime)
			case KindMusic:
				if !audioExt[x] {
					continue
				}
				fillMusic(&it, dir)
			case KindTheater:
				if !videoExt[x] {
					if photoExt[x] {
						base := strings.ToLower(strings.TrimSuffix(e.Name, path.Ext(e.Name)))
						for _, p := range posters {
							if base == p && dirPoster[cur] == "" {
								dirPoster[cur] = e.Path
							}
						}
					}
					continue
				}
				fillTheater(&it, dir)
				base := strings.TrimSuffix(e.Name, path.Ext(e.Name))
				for _, pe := range []string{".jpg", ".png"} {
					for _, suf := range []string{"-poster", ""} {
						if real, ok := names[strings.ToLower(base+suf+pe)]; ok && it.Poster == "" {
							it.Poster = path.Join(cur, real)
						}
					}
				}
				if real, ok := names[strings.ToLower(base+".nfo")]; ok {
					dirNFO[it.Path] = path.Join(cur, real)
				}
				for _, real := range names {
					if sub, ok := subFor(base, real); ok {
						sub.Path = path.Join(cur, real)
						it.Subs = append(it.Subs, sub)
					}
				}
				sort.Slice(it.Subs, func(i, j int) bool { return it.Subs[i].Path < it.Subs[j].Path })
			}
			items = append(items, it)
		}
		l.mu.Lock()
		l.st.Seen, l.st.Items, l.st.Current = seen, len(items), cur
		l.mu.Unlock()
		return nil
	}, func(string, error) { l.mu.Lock(); l.st.Skipped++; l.mu.Unlock() })
	if err != nil {
		return nil, err
	}
	if l.Kind == KindTheater {
		for i := range items {
			it := &items[i]
			if it.Poster == "" {
				// A movie uses its own folder's poster; an episode may use the
				// season folder's or the show folder's.
				d := it.Folder
				for hops := 0; hops < 3; hops++ {
					if p := dirPoster[d]; p != "" {
						it.Poster = p
						break
					}
					if it.Show == "" || d == dir || d == "." || d == "" {
						break
					}
					d = path.Dir(d)
				}
			}
			if nfo := dirNFO[it.Path]; nfo != "" && open != nil {
				applyNFO(ctx, open, fsName, nfo, it)
			}
		}
	}
	sort.Slice(items, func(i, j int) bool { return items[i].Path < items[j].Path })
	if l.Kind == KindMusic && open != nil {
		l.readMusicTags(ctx, open, fsName, items)
	}
	return items, nil
}

// readMusicTags reads embedded tags for new or changed files, reusing what an
// earlier scan already learned about unchanged ones.
func (l *Library) readMusicTags(ctx context.Context, open Opener, fsName string, items []Item) {
	l.mu.Lock()
	old := map[string]Item{}
	for _, it := range l.d.Items {
		if it.Tagged {
			old[it.Path] = it
		}
	}
	l.mu.Unlock()
	var todo []int
	for i := range items {
		if o, ok := old[items[i].Path]; ok && o.Size == items[i].Size && o.ModTime.Equal(items[i].ModTime) {
			items[i].Artist, items[i].Album, items[i].Title, items[i].Track, items[i].Tagged = o.Artist, o.Album, o.Title, o.Track, true
			continue
		}
		if tagExt[ext(items[i].Name)] {
			todo = append(todo, i)
		}
	}
	l.mu.Lock()
	l.st.Current = "reading tags"
	l.mu.Unlock()
	_ = Each(ctx, tagWorkers, todo, func(_ int, i int) {
		readTags(ctx, open, fsName, &items[i])
		items[i].Tagged = true
	})
}

var (
	reDate1  = regexp.MustCompile(`(?:^|[^0-9])((?:19|20)\d\d)[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12]\d|3[01])(?:[^0-9]|$)`)
	reDate2  = regexp.MustCompile(`(?:^|/)((?:19|20)\d\d)/(0[1-9]|1[0-2])(?:/|$)`)
	reEp     = regexp.MustCompile(`(?i)\bs(\d{1,2})\s?e(\d{1,3})\b|\b(\d{1,2})x(\d{2,3})\b`)
	reSeason = regexp.MustCompile(`(?i)^(season|series|staffel|saison|temporada)[ ._-]*(\d{1,2})$`)
	reYear   = regexp.MustCompile(`[\(\[. ]((?:19|20)\d\d)[\)\]. ]?`)
	reJunk   = regexp.MustCompile(`(?i)[\(\[ .](2160p|1080p|720p|480p|4k|bluray|brrip|bdrip|webrip|web-dl|hdtv|dvdrip|x264|x265|h264|h265|hevc|aac|ac3|dts|remux)\b.*$`)
	reTrack  = regexp.MustCompile(`^(?:(?:cd|disc)?\d{1,2}[-.])?(\d{1,3})[ ._-]+(.+)$`)
)

// PathDate guesses when a picture was taken: a date in the file name
// (IMG_20240315_…), else a year/month folder (…/2024/03/…), else the modified time.
func PathDate(p string, mod time.Time) time.Time {
	if m := reDate1.FindStringSubmatch(path.Base(p)); m != nil {
		y, _ := strconv.Atoi(m[1])
		mo, _ := strconv.Atoi(m[2])
		d, _ := strconv.Atoi(m[3])
		return time.Date(y, time.Month(mo), d, 12, 0, 0, 0, time.UTC)
	}
	if m := reDate2.FindStringSubmatch(p); m != nil {
		y, _ := strconv.Atoi(m[1])
		mo, _ := strconv.Atoi(m[2])
		return time.Date(y, time.Month(mo), 15, 12, 0, 0, 0, time.UTC)
	}
	return mod
}

func clean(s string) string {
	s = strings.NewReplacer("_", " ").Replace(s)
	if strings.Count(s, ".") > 1 || (strings.Contains(s, ".") && !strings.Contains(s, " ")) {
		s = strings.ReplaceAll(s, ".", " ")
	}
	return strings.Join(strings.Fields(s), " ")
}

// fillMusic reads Artist/Album/NN - Title from the folders; tags are not read.
func fillMusic(it *Item, root string) {
	rel := strings.TrimPrefix(strings.TrimPrefix(it.Path, root), "/")
	parts := strings.Split(rel, "/")
	base := strings.TrimSuffix(parts[len(parts)-1], path.Ext(parts[len(parts)-1]))
	it.Title = clean(base)
	if m := reTrack.FindStringSubmatch(base); m != nil {
		it.Track, _ = strconv.Atoi(m[1])
		it.Title = clean(strings.TrimPrefix(strings.TrimSpace(m[2]), "- "))
	}
	switch {
	case len(parts) >= 3:
		it.Artist, it.Album = clean(parts[len(parts)-3]), clean(parts[len(parts)-2])
	case len(parts) == 2:
		it.Artist, it.Album = clean(parts[0]), "Singles"
	default:
		it.Artist, it.Album = "Unknown artist", "Singles"
	}
	if i := strings.Index(it.Title, " - "); i > 0 && len(parts) < 3 {
		it.Artist, it.Title = it.Title[:i], strings.TrimSpace(it.Title[i+3:])
	}
}

// fillTheater tells movies from episodes and cleans names up.
func fillTheater(it *Item, root string) {
	base := strings.TrimSuffix(it.Name, path.Ext(it.Name))
	rel := strings.TrimPrefix(strings.TrimPrefix(it.Path, root), "/")
	parts := strings.Split(rel, "/")
	if m := reEp.FindStringSubmatch(base); m != nil {
		a, b := m[1], m[2]
		if a == "" {
			a, b = m[3], m[4]
		}
		it.Season, _ = strconv.Atoi(a)
		it.Episode, _ = strconv.Atoi(b)
		// The show is the nearest folder that is not just "Season 2".
		for i := len(parts) - 2; i >= 0; i-- {
			if !reSeason.MatchString(parts[i]) {
				it.Show = cleanTitle(parts[i])
				break
			}
		}
		if it.Show == "" {
			it.Show = cleanTitle(base[:strings.Index(strings.ToLower(base), strings.ToLower(m[0]))])
		}
		if it.Show == "" {
			it.Show = "Unsorted"
		}
		rest := strings.TrimSpace(strings.Trim(base[strings.Index(base, m[0])+len(m[0]):], " ._-"))
		it.Title = cleanTitle(rest)
		return
	}
	// A movie: the file's name, or its folder's when the file is just "movie.mkv".
	name := base
	if len(parts) >= 2 && reYear.MatchString(parts[len(parts)-2]) && !reYear.MatchString(base) {
		name = parts[len(parts)-2]
	}
	if m := reYear.FindStringSubmatch(name); m != nil {
		it.Year, _ = strconv.Atoi(m[1])
	}
	it.Title = cleanTitle(name)
}

func cleanTitle(s string) string {
	if i := reYear.FindStringIndex(s); i != nil {
		s = s[:i[0]]
	}
	s = reJunk.ReplaceAllString(s, "")
	return strings.Trim(clean(s), " -")
}

type nfoDoc struct {
	Title string `xml:"title"`
	Year  int    `xml:"year"`
	Plot  string `xml:"plot"`
}

// applyNFO reads Kodi-style .nfo metadata (the Apple app writes the same files).
func applyNFO(ctx context.Context, open Opener, fsName, p string, it *Item) {
	rc, _, err := open.Open(ctx, fsName, p, 0, 256<<10)
	if err != nil {
		return
	}
	defer func() { _ = rc.Close() }()
	b, _ := io.ReadAll(io.LimitReader(rc, 256<<10))
	var n nfoDoc
	d := xml.NewDecoder(strings.NewReader(string(b)))
	d.Strict = false
	d.CharsetReader = func(_ string, in io.Reader) (io.Reader, error) { return in, nil }
	if d.Decode(&n) != nil && n.Title == "" {
		return
	}
	if t := strings.TrimSpace(n.Title); t != "" && it.Season == 0 {
		it.Title = t
	}
	if n.Year > 1800 {
		it.Year = n.Year
	}
	it.Plot = strings.TrimSpace(n.Plot)
}

// ---- queries ----

// PhotoMonth is one month of the timeline.
type PhotoMonth struct {
	Month int `json:"month"`
	Count int `json:"count"`
}

// PhotoYear is one year of the timeline.
type PhotoYear struct {
	Year   int          `json:"year"`
	Count  int          `json:"count"`
	Months []PhotoMonth `json:"months"`
}

// Timeline counts pictures and videos by year and month, newest first.
func (l *Library) Timeline() []PhotoYear {
	l.mu.Lock()
	defer l.mu.Unlock()
	byYear := map[int]map[int]int{}
	for _, it := range l.d.Items {
		y, m := it.Date.Year(), int(it.Date.Month())
		if byYear[y] == nil {
			byYear[y] = map[int]int{}
		}
		byYear[y][m]++
	}
	out := []PhotoYear{}
	for y, ms := range byYear {
		py := PhotoYear{Year: y}
		for m, n := range ms {
			py.Months = append(py.Months, PhotoMonth{m, n})
			py.Count += n
		}
		sort.Slice(py.Months, func(i, j int) bool { return py.Months[i].Month > py.Months[j].Month })
		out = append(out, py)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Year > out[j].Year })
	return out
}

// Month lists one month's items, newest first. Month 0 means the whole year.
func (l *Library) Month(year, month int) []Item {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := []Item{}
	for _, it := range l.d.Items {
		if it.Date.Year() == year && (month == 0 || int(it.Date.Month()) == month) {
			out = append(out, it)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Date.After(out[j].Date) })
	return out
}

// Album is a folder of pictures.
type Album struct {
	Folder string `json:"folder"`
	Name   string `json:"name"`
	Count  int    `json:"count"`
	Cover  string `json:"cover"`
}

// Albums lists folders by size; the cover is the folder's newest picture.
func (l *Library) Albums() []Album {
	l.mu.Lock()
	defer l.mu.Unlock()
	by := map[string]*Album{}
	newest := map[string]time.Time{}
	for _, it := range l.d.Items {
		a := by[it.Folder]
		if a == nil {
			a = &Album{Folder: it.Folder, Name: path.Base(it.Folder)}
			if it.Folder == "" || it.Folder == "." {
				a.Name = "Top level"
			}
			by[it.Folder] = a
		}
		a.Count++
		if !it.Video && it.Date.After(newest[it.Folder]) {
			newest[it.Folder], a.Cover = it.Date, it.Path
		}
	}
	out := []Album{}
	for _, a := range by {
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Count != out[j].Count {
			return out[i].Count > out[j].Count
		}
		return out[i].Folder < out[j].Folder
	})
	return out
}

// FolderItems lists one album's items by date.
func (l *Library) FolderItems(folder string) []Item {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := []Item{}
	for _, it := range l.d.Items {
		if it.Folder == folder {
			out = append(out, it)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Date.Before(out[j].Date) })
	return out
}

// Artist and its albums, for the music browser.
type Artist struct {
	Name   string `json:"name"`
	Albums int    `json:"albums"`
	Tracks int    `json:"tracks"`
}

// Artists lists artists A to Z.
func (l *Library) Artists() []Artist {
	l.mu.Lock()
	defer l.mu.Unlock()
	albums := map[string]map[string]bool{}
	tracks := map[string]int{}
	for _, it := range l.d.Items {
		if albums[it.Artist] == nil {
			albums[it.Artist] = map[string]bool{}
		}
		albums[it.Artist][it.Album] = true
		tracks[it.Artist]++
	}
	out := []Artist{}
	for a, al := range albums {
		out = append(out, Artist{a, len(al), tracks[a]})
	}
	sort.Slice(out, func(i, j int) bool { return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name) })
	return out
}

// Tracks lists an artist's tracks (album "" = all), album then track order.
func (l *Library) Tracks(artist, album string) []Item {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := []Item{}
	for _, it := range l.d.Items {
		if it.Artist == artist && (album == "" || it.Album == album) {
			out = append(out, it)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Album != out[j].Album {
			return out[i].Album < out[j].Album
		}
		if out[i].Track != out[j].Track {
			return out[i].Track < out[j].Track
		}
		return out[i].Path < out[j].Path
	})
	return out
}

// Search finds music by title, artist or album, up to limit.
func (l *Library) Search(q string, limit int) []Item {
	q = strings.ToLower(strings.TrimSpace(q))
	l.mu.Lock()
	defer l.mu.Unlock()
	out := []Item{}
	if q == "" {
		return out
	}
	for _, it := range l.d.Items {
		hay := strings.ToLower(it.Title + " " + it.Artist + " " + it.Album + " " + it.Show)
		if strings.Contains(hay, q) {
			out = append(out, it)
			if len(out) >= limit {
				break
			}
		}
	}
	return out
}

// Shelf is the theater home: movies and shows, newest first within each.
type Shelf struct {
	Movies   []Item              `json:"movies"`
	Shows    []Show              `json:"shows"`
	Continue []Item              `json:"continue"`
	Progress map[string]Progress `json:"progress"`
}

// Show is a series with its episodes in order.
type Show struct {
	Name     string `json:"name"`
	Poster   string `json:"poster,omitempty"`
	Seasons  int    `json:"seasons"`
	Episodes []Item `json:"episodes"`
}

// Theater builds the shelf. "Continue watching" is anything started and not
// nearly finished, most recent first.
func (l *Library) Theater() Shelf {
	l.mu.Lock()
	defer l.mu.Unlock()
	sh := Shelf{Movies: []Item{}, Shows: []Show{}, Continue: []Item{}, Progress: map[string]Progress{}}
	shows := map[string]*Show{}
	for _, it := range l.d.Items {
		if it.Season == 0 && it.Episode == 0 {
			sh.Movies = append(sh.Movies, it)
		} else {
			s := shows[it.Show]
			if s == nil {
				s = &Show{Name: it.Show}
				shows[it.Show] = s
			}
			if s.Poster == "" {
				s.Poster = it.Poster
			}
			s.Episodes = append(s.Episodes, it)
		}
	}
	sort.Slice(sh.Movies, func(i, j int) bool { return strings.ToLower(sh.Movies[i].Title) < strings.ToLower(sh.Movies[j].Title) })
	for _, s := range shows {
		sort.Slice(s.Episodes, func(i, j int) bool {
			a, b := s.Episodes[i], s.Episodes[j]
			if a.Season != b.Season {
				return a.Season < b.Season
			}
			return a.Episode < b.Episode
		})
		seasons := map[int]bool{}
		for _, e := range s.Episodes {
			seasons[e.Season] = true
		}
		s.Seasons = len(seasons)
		sh.Shows = append(sh.Shows, *s)
	}
	sort.Slice(sh.Shows, func(i, j int) bool { return strings.ToLower(sh.Shows[i].Name) < strings.ToLower(sh.Shows[j].Name) })
	type cw struct {
		it Item
		at time.Time
	}
	var started []cw
	for p, pr := range l.d.Progress {
		sh.Progress[p] = pr
		if i, ok := l.idx[p]; ok && pr.Position > 10 && (pr.Duration <= 0 || pr.Position < pr.Duration*0.95) {
			started = append(started, cw{l.d.Items[i], pr.At})
		}
	}
	sort.Slice(started, func(i, j int) bool { return started[i].at.After(started[j].at) })
	for _, s := range started {
		sh.Continue = append(sh.Continue, s.it)
	}
	return sh
}

// SetProgress remembers where someone stopped. Unknown paths are refused.
func (l *Library) SetProgress(p string, pos, dur float64) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, ok := l.idx[strings.Trim(p, "/")]; !ok {
		return errors.New("not in the library")
	}
	if pos < 0 || dur < 0 || pos != pos || dur != dur {
		return errors.New("bad position")
	}
	if l.d.Progress == nil {
		l.d.Progress = map[string]Progress{}
	}
	l.d.Progress[strings.Trim(p, "/")] = Progress{pos, dur, time.Now()}
	l.save()
	return nil
}

// Playlists returns the saved playlists.
func (l *Library) Playlists() []Playlist {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]Playlist{}, l.d.Playlists...)
}

// SavePlaylist creates or replaces a playlist; only indexed paths are kept.
func (l *Library) SavePlaylist(name string, paths []string) error {
	name = strings.TrimSpace(name)
	if name == "" || len(name) > 100 {
		return errors.New("give the playlist a name (up to 100 characters)")
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	keep := []string{}
	for _, p := range paths {
		if _, ok := l.idx[strings.Trim(p, "/")]; ok {
			keep = append(keep, strings.Trim(p, "/"))
		}
	}
	for i := range l.d.Playlists {
		if strings.EqualFold(l.d.Playlists[i].Name, name) {
			l.d.Playlists[i].Paths = keep
			l.save()
			return nil
		}
	}
	l.d.Playlists = append(l.d.Playlists, Playlist{name, keep})
	l.save()
	return nil
}

// DeletePlaylist removes one by name; it reports whether it existed.
func (l *Library) DeletePlaylist(name string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	for i := range l.d.Playlists {
		if strings.EqualFold(l.d.Playlists[i].Name, name) {
			l.d.Playlists = append(l.d.Playlists[:i], l.d.Playlists[i+1:]...)
			l.save()
			return true
		}
	}
	return false
}

// Remove drops items from the index (after a delete in the storage).
func (l *Library) Remove(p string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	i, ok := l.idx[strings.Trim(p, "/")]
	if !ok {
		return
	}
	l.d.Items = append(l.d.Items[:i], l.d.Items[i+1:]...)
	l.reindex()
	l.st.Items = len(l.d.Items)
	l.save()
}

// RecordPlay adds a listen to the music history. Unknown paths are refused; the
// history keeps the last 500 listens.
func (l *Library) RecordPlay(p string) error {
	p = strings.Trim(p, "/")
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, ok := l.idx[p]; !ok {
		return errors.New("not in the library")
	}
	l.d.Plays = append(l.d.Plays, Play{p, time.Now()})
	if len(l.d.Plays) > 500 {
		l.d.Plays = l.d.Plays[len(l.d.Plays)-500:]
	}
	l.save()
	return nil
}

// HistoryEntry is a track with when it was last played and how often.
type HistoryEntry struct {
	Item
	Last  time.Time `json:"last"`
	Plays int       `json:"plays"`
}

// History returns the most recently played distinct tracks, newest first,
// with play counts over the kept history. Tracks no longer indexed are skipped.
func (l *Library) History(limit int) []HistoryEntry {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := []HistoryEntry{}
	at := map[string]int{}
	for i := len(l.d.Plays) - 1; i >= 0; i-- {
		pl := l.d.Plays[i]
		i2, ok := l.idx[pl.Path]
		if !ok {
			continue
		}
		if j, seen := at[pl.Path]; seen {
			out[j].Plays++
			continue
		}
		at[pl.Path] = len(out)
		out = append(out, HistoryEntry{Item: l.d.Items[i2], Last: pl.At, Plays: 1})
	}
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

// Subtitles returns the sidecar subtitle file at p for the video v, only if
// the index lists it (so the route cannot read other files).
func (l *Library) Subtitle(video string, n int) (Sub, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	i, ok := l.idx[strings.Trim(video, "/")]
	if !ok || n < 0 || n >= len(l.d.Items[i].Subs) {
		return Sub{}, false
	}
	return l.d.Items[i].Subs[n], true
}
