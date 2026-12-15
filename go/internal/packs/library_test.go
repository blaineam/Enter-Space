package packs

import (
	"context"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/packs/fakeremote"
)

func scanLib(t *testing.T, kind string, r *fakeremote.Remote, dir string) *Library {
	t.Helper()
	l := OpenLibrary(kind, t.TempDir())
	l.Start(r, r, "r:", dir)
	l.Wait()
	if s := l.State(); !s.Done || s.Error != "" {
		t.Fatalf("scan %+v", s)
	}
	return l
}

func TestPathDate(t *testing.T) {
	mod := time.Date(2020, 5, 5, 0, 0, 0, 0, time.UTC)
	for p, want := range map[string]string{
		"x/IMG_20240315_101010.jpg": "2024-03-15",
		"x/2023-07-04 party.jpg":    "2023-07-04",
		"pics/2019/08/a.jpg":        "2019-08-15",
		"x/a.jpg":                   "2020-05-05",
		"x/12345678901.jpg":         "2020-05-05", // a long number is not a date
	} {
		if got := PathDate(p, mod).Format("2006-01-02"); got != want {
			t.Errorf("%s -> %s, want %s", p, got, want)
		}
	}
}

func TestPhotosLibrary(t *testing.T) {
	r := fakeremote.New()
	r.Put("Pics/2024/03/IMG_20240315_1.jpg", []byte("x"), t0, "")
	r.Put("Pics/2024/03/IMG_20240316_2.jpg", []byte("x"), t0, "")
	r.Put("Pics/2023/b.png", []byte("x"), time.Date(2023, 12, 25, 0, 0, 0, 0, time.UTC), "")
	r.Put("Pics/2023/clip.mp4", []byte("x"), time.Date(2023, 12, 26, 0, 0, 0, 0, time.UTC), "")
	r.Put("Pics/notes.txt", []byte("x"), t0, "")
	l := scanLib(t, KindPhotos, r, "Pics")
	tl := l.Timeline()
	if len(tl) != 2 || tl[0].Year != 2024 || tl[0].Count != 2 || tl[1].Year != 2023 || tl[1].Count != 2 {
		t.Fatalf("timeline %+v", tl)
	}
	if m := l.Month(2024, 3); len(m) != 2 || m[0].Name != "IMG_20240316_2.jpg" {
		t.Fatalf("month %+v", m)
	}
	if len(l.Month(2023, 0)) != 2 || len(l.Month(1999, 1)) != 0 {
		t.Error("year query")
	}
	als := l.Albums()
	if len(als) != 2 || als[0].Count != 2 || als[0].Cover == "" {
		t.Fatalf("albums %+v", als)
	}
	if got := l.FolderItems("Pics/2023"); len(got) != 2 || !got[1].Video {
		t.Fatalf("folder %+v", got)
	}
	if _, ok := l.Lookup("Pics/notes.txt"); ok {
		t.Error("a text file must not be servable")
	}
	if _, ok := l.Lookup("/Pics/2023/b.png"); !ok {
		t.Error("indexed file")
	}
	// The index survives a restart.
	again := OpenLibrary(KindPhotos, strings.TrimSuffix(l.file, "/library-photos.json"))
	if again.State().Items != 4 || !again.State().Done || len(again.Timeline()) != 2 {
		t.Fatalf("reload %+v", again.State())
	}
	l.Remove("Pics/2023/b.png")
	l.Remove("nope")
	if l.State().Items != 3 {
		t.Error("remove")
	}
}

func TestMusicLibrary(t *testing.T) {
	r := fakeremote.New()
	for _, p := range []string{
		"Music/Pink Floyd/The Wall/02 - Another Brick.mp3",
		"Music/Pink Floyd/The Wall/01 - In The Flesh.flac",
		"Music/Pink Floyd/Animals/01 Pigs.mp3",
		"Music/Daft_Punk/Discovery/03.One_More_Time.m4a",
		"Music/Loose/Some Artist - A Song.mp3",
		"Music/lonely.ogg",
		"Music/cover.jpg",
	} {
		r.Put(p, []byte("a"), t0, "")
	}
	l := scanLib(t, KindMusic, r, "Music")
	ar := l.Artists()
	names := []string{}
	for _, a := range ar {
		names = append(names, a.Name)
	}
	if strings.Join(names, "|") != "Daft Punk|Pink Floyd|Some Artist|Unknown artist" {
		t.Fatalf("artists %v", names)
	}
	if ar[1].Albums != 2 || ar[1].Tracks != 3 {
		t.Errorf("Pink Floyd %+v", ar[1])
	}
	tr := l.Tracks("Pink Floyd", "")
	if len(tr) != 3 || tr[0].Album != "Animals" || tr[1].Title != "In The Flesh" || tr[1].Track != 1 || tr[2].Track != 2 {
		t.Fatalf("tracks %+v", tr)
	}
	if got := l.Tracks("Pink Floyd", "The Wall"); len(got) != 2 {
		t.Errorf("album %d", len(got))
	}
	if got := l.Search("one more", 10); len(got) != 1 || got[0].Artist != "Daft Punk" || got[0].Track != 3 {
		t.Errorf("search %+v", got)
	}
	if got := l.Search("", 10); len(got) != 0 {
		t.Error("empty query")
	}
	if got := l.Search("e", 2); len(got) != 2 {
		t.Error("limit")
	}
	if got := l.Tracks("Some Artist", ""); len(got) != 1 || got[0].Title != "A Song" {
		t.Errorf("artist - title: %+v", got)
	}
	if _, ok := l.Lookup("Music/cover.jpg"); ok {
		t.Error("cover is not music")
	}

	// Playlists keep only indexed paths and replace by name.
	if err := l.SavePlaylist("  ", nil); err == nil {
		t.Error("blank name")
	}
	must := func(err error) {
		if err != nil {
			t.Fatal(err)
		}
	}
	must(l.SavePlaylist("Road", []string{"Music/Pink Floyd/Animals/01 Pigs.mp3", "Music/ghost.mp3"}))
	must(l.SavePlaylist("road", []string{"Music/lonely.ogg"}))
	if p := l.Playlists(); len(p) != 1 || len(p[0].Paths) != 1 || p[0].Paths[0] != "Music/lonely.ogg" {
		t.Fatalf("playlists %+v", p)
	}
	reload := OpenLibrary(KindMusic, strings.TrimSuffix(l.file, "/library-music.json"))
	if len(reload.Playlists()) != 1 {
		t.Error("playlist lost on restart")
	}
	if !l.DeletePlaylist("ROAD") || l.DeletePlaylist("road") {
		t.Error("delete playlist")
	}
}

func TestTheaterLibrary(t *testing.T) {
	r := fakeremote.New()
	put := func(p, body string) { r.Put(p, []byte(body), t0, "") }
	put("TV/Show One/poster.jpg", "img")
	put("TV/Show One/Season 1/Show.One.S01E02.Second.1080p.WEB-DL.mkv", "v")
	put("TV/Show One/Season 1/Show.One.S01E01.Pilot.mkv", "v")
	put("TV/Show One/Season 2/Show One 2x01.mp4", "v")
	put("Movies/Big Movie (2019)/Big Movie (2019).mkv", "v")
	put("Movies/Big Movie (2019)/folder.jpg", "img")
	put("Movies/Other.Film.2015.1080p.BluRay.x264.mp4", "v")
	put("Movies/Other.Film.2015.1080p.BluRay.x264-poster.jpg", "img")
	put("Movies/Other.Film.2015.1080p.BluRay.x264.nfo", `<movie><title>Other Film: Redux</title><year>2016</year><plot> A plot. </plot></movie>`)
	put("Movies/movie.mkv", "v")
	l := scanLib(t, KindTheater, r, "")
	sh := l.Theater()
	if len(sh.Movies) != 3 || len(sh.Shows) != 1 {
		t.Fatalf("movies=%d shows=%d: %+v", len(sh.Movies), len(sh.Shows), sh.Shows)
	}
	s := sh.Shows[0]
	if s.Name != "Show One" || s.Seasons != 2 || len(s.Episodes) != 3 || s.Episodes[0].Title != "Pilot" || s.Episodes[1].Episode != 2 || s.Episodes[1].Title != "Second" || s.Episodes[2].Season != 2 {
		t.Fatalf("show %+v", s)
	}
	if s.Poster != "TV/Show One/poster.jpg" || !l.IsPoster(s.Poster) || l.IsPoster("TV/nothing.jpg") {
		t.Errorf("show poster %q", s.Poster)
	}
	var big, other Item
	for _, m := range sh.Movies {
		switch {
		case m.Year == 2019:
			big = m
		case m.Year == 2016:
			other = m
		}
	}
	if big.Title != "Big Movie" || big.Poster != "Movies/Big Movie (2019)/folder.jpg" {
		t.Errorf("big %+v", big)
	}
	if other.Title != "Other Film: Redux" || other.Plot != "A plot." || other.Poster == "" {
		t.Errorf("nfo/poster %+v", other)
	}

	// Continue watching: started, not nearly done, newest first.
	if err := l.SetProgress("nope.mkv", 5, 10); err == nil {
		t.Error("unknown path")
	}
	if err := l.SetProgress("Movies/movie.mkv", -1, 10); err == nil {
		t.Error("negative")
	}
	if err := l.SetProgress("Movies/movie.mkv", 100, 1000); err != nil {
		t.Fatal(err)
	}
	time.Sleep(2 * time.Millisecond)
	_ = l.SetProgress(big.Path, 300, 600)
	_ = l.SetProgress(other.Path, 590, 600) // nearly finished
	_ = l.SetProgress(s.Episodes[0].Path, 3, 600)
	sh = l.Theater()
	if len(sh.Continue) != 2 || sh.Continue[0].Path != big.Path || sh.Continue[1].Path != "Movies/movie.mkv" || sh.Progress[big.Path].Position != 300 {
		t.Fatalf("continue %+v", sh.Continue)
	}
}

func TestRangeFileAndThumbs(t *testing.T) {
	r := fakeremote.New()
	r.Put("a/song.bin", []byte("0123456789"), t0, "")
	rf := NewRangeFile(context.Background(), r, "r:", "a/song.bin", 10)
	b := make([]byte, 4)
	if n, _ := io.ReadFull(rf, b); n != 4 || string(b) != "0123" {
		t.Fatalf("read %q", b)
	}
	if p, _ := rf.Seek(-3, io.SeekEnd); p != 7 {
		t.Fatalf("seek end %d", p)
	}
	rest, _ := io.ReadAll(rf)
	if string(rest) != "789" {
		t.Errorf("after seek %q", rest)
	}
	if _, err := rf.Read(b); err != io.EOF {
		t.Errorf("past the end: %v", err)
	}
	if p, _ := rf.Seek(2, io.SeekStart); p != 2 {
		t.Error("seek start")
	}
	if p, _ := rf.Seek(1, io.SeekCurrent); p != 3 {
		t.Error("seek current")
	}
	if _, err := rf.Seek(-1, io.SeekStart); err == nil {
		t.Error("negative seek")
	}
	if _, err := rf.Seek(0, 9); err == nil {
		t.Error("bad whence")
	}
	if rf.Close() != nil || rf.Close() != nil {
		t.Error("close")
	}
	missing := NewRangeFile(context.Background(), r, "r:", "nope", 5)
	if _, err := missing.Read(b); err == nil {
		t.Error("missing file")
	}

	r.Put("p/big.png", encPNG(pic(900, 600, 0)), t0, "")
	r.Put("p/bad.png", []byte("junk"), t0, "")
	th := &Thumbs{Dir: t.TempDir()}
	size := int64(len(r.Files["p/big.png"].Data))
	img, err := th.Get(context.Background(), r, "r:", "p/big.png", size, 1, 200)
	if err != nil {
		t.Fatal(err)
	}
	cfg, _, derr := decodeConfig(img)
	if derr != nil || cfg.Width != 200 || cfg.Height != 133 {
		t.Fatalf("thumb %+v %v", cfg, derr)
	}
	opens := r.Called("open")
	if _, err := th.Get(context.Background(), r, "r:", "p/big.png", size, 1, 200); err != nil || r.Called("open") != opens {
		t.Error("second request must come from the cache")
	}
	if _, err := th.Get(context.Background(), r, "r:", "p/bad.png", 4, 1, 200); err == nil {
		t.Error("undecodable picture")
	}
	th.Max = 10
	if _, err := th.Get(context.Background(), r, "r:", "p/big.png", size, 1, 200); err == nil {
		t.Error("too large")
	}
	if _, err := (&Thumbs{Dir: t.TempDir()}).Get(context.Background(), r, "r:", "p/none.png", 5, 1, 0); err == nil {
		t.Error("missing picture")
	}
}
