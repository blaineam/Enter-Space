package packs

import (
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space-light/internal/packs/fakeremote"
)

// id3 builds a minimal ID3v2.3 tag followed by some audio-like bytes.
func id3(title, artist, album, track string) []byte {
	frame := func(id, text string) []byte {
		body := append([]byte{0}, text...) // ISO-8859-1
		n := len(body)
		return append(append([]byte(id), byte(n>>24), byte(n>>16), byte(n>>8), byte(n), 0, 0), body...)
	}
	var fr []byte
	fr = append(fr, frame("TIT2", title)...)
	fr = append(fr, frame("TPE1", artist)...)
	fr = append(fr, frame("TALB", album)...)
	fr = append(fr, frame("TRCK", track)...)
	n := len(fr)
	hdr := []byte{'I', 'D', '3', 3, 0, 0, byte(n >> 21 & 0x7f), byte(n >> 14 & 0x7f), byte(n >> 7 & 0x7f), byte(n & 0x7f)}
	return append(append(hdr, fr...), make([]byte, 2000)...)
}

func TestMusicTagsBeatFolderNamesAndAreReusedOnRescan(t *testing.T) {
	r := fakeremote.New()
	r.Put("Music/Misc/untagged folder song.mp3", id3("Real Title", "Real Artist", "Real Album", "7/12"), t0, "")
	r.Put("Music/Band/Album/01 - Tone.mp3", []byte("no tag here, just bytes"), t0, "")
	r.Put("Music/Band/Album/02 - Wave.wav", []byte("RIFF....WAVE"), t0, "")
	r.Put("Music/Band/Album/03 - Broken.mp3", append([]byte("ID3"), 3, 0, 0, 0, 0, 0, 99), t0, "")
	dir := t.TempDir()
	scan := func() *Library {
		l := OpenLibrary(KindMusic, dir)
		l.Start(r, r, "r:", "Music")
		l.Wait()
		if s := l.State(); !s.Done || s.Error != "" {
			t.Fatalf("scan %+v", s)
		}
		return l
	}
	l := scan()
	get := func(p string) Item { it, _ := l.Lookup(p); return it }
	tagged := get("Music/Misc/untagged folder song.mp3")
	if tagged.Title != "Real Title" || tagged.Artist != "Real Artist" || tagged.Album != "Real Album" || tagged.Track != 7 {
		t.Fatalf("tags not applied: %+v", tagged)
	}
	plain := get("Music/Band/Album/01 - Tone.mp3")
	if plain.Artist != "Band" || plain.Album != "Album" || plain.Track != 1 || plain.Title != "Tone" {
		t.Errorf("an untagged file must keep its folder names: %+v", plain)
	}
	if b := get("Music/Band/Album/03 - Broken.mp3"); b.Artist != "Band" || b.Track != 3 {
		t.Errorf("a broken tag must not erase the folder names: %+v", b)
	}
	if got := l.Artists(); len(got) != 2 {
		t.Errorf("artists %+v", got)
	}
	opens := r.Called("open")
	if opens == 0 || opens > 12 {
		t.Errorf("tag reads used %d ranged opens for 3 tag-capable files", opens)
	}
	// A wav is never probed, and a rescan of unchanged files reads nothing.
	_ = scan()
	if r.Called("open") != opens {
		t.Errorf("rescan re-read tags: %d -> %d opens", opens, r.Called("open"))
	}
	// A changed file is read again.
	r.Put("Music/Misc/untagged folder song.mp3", id3("New Title", "Real Artist", "Real Album", "7"), t0.Add(time.Hour), "")
	l = scan()
	if it, _ := l.Lookup("Music/Misc/untagged folder song.mp3"); it.Title != "New Title" {
		t.Errorf("changed file kept stale tags: %+v", it)
	}
}

func TestMusicPlayHistory(t *testing.T) {
	r := fakeremote.New()
	for _, n := range []string{"a", "b", "c"} {
		r.Put("Music/Band/Album/0"+n+" - "+n+".wav", []byte("x"), t0, "")
	}
	dir := t.TempDir()
	l := OpenLibrary(KindMusic, dir)
	l.Start(r, r, "r:", "Music")
	l.Wait()
	a, b := "Music/Band/Album/0a - a.wav", "Music/Band/Album/0b - b.wav"
	for _, p := range []string{a, b, a, a} {
		if err := l.RecordPlay(p); err != nil {
			t.Fatal(err)
		}
	}
	if err := l.RecordPlay("Music/not/indexed.wav"); err == nil {
		t.Error("an unknown path must be refused")
	}
	h := l.History(10)
	if len(h) != 2 || h[0].Path != a || h[0].Plays != 3 || h[1].Path != b || h[1].Plays != 1 {
		t.Fatalf("history %+v", h)
	}
	if got := l.History(1); len(got) != 1 {
		t.Errorf("limit: %d", len(got))
	}
	// It survives a restart, and a removed track drops out.
	l2 := OpenLibrary(KindMusic, dir)
	if got := l2.History(10); len(got) != 2 || got[0].Plays != 3 {
		t.Fatalf("after reopen %+v", got)
	}
	l2.Remove(a)
	if got := l2.History(10); len(got) != 1 || got[0].Path != b {
		t.Errorf("removed track still listed: %+v", got)
	}
	for i := 0; i < 600; i++ {
		_ = l2.RecordPlay(b)
	}
	if got := l2.History(10); got[0].Plays > 500 {
		t.Errorf("history not capped: %d", got[0].Plays)
	}
}

func TestSubtitleLabelsAndConversion(t *testing.T) {
	for _, c := range []struct {
		base, file, label, lang string
		ok                      bool
	}{
		{"Film", "Film.srt", "Subtitles", "", true},
		{"Film", "film.EN.srt", "English", "en", true},
		{"Film", "Film.de.forced.vtt", "Deutsch (forced)", "de", true},
		{"Film", "Film.pt-br.srt", "pt-br", "", true},
		{"Film", "Film 2.srt", "", "", false},
		{"Film", "Film.mp4", "", "", false},
		{"Film", "Other.srt", "", "", false},
	} {
		s, ok := subFor(c.base, c.file)
		if ok != c.ok || (ok && (s.Label != c.label || s.Lang != c.lang)) {
			t.Errorf("%s: got %+v %v", c.file, s, ok)
		}
	}
	srt := "\xef\xbb\xbf1\r\n00:00:01,500 --> 00:00:03,000\r\n<font color=\"red\">Hello</font>\r\n\r\n2\r\n00:00:04,000 --> 00:00:05,25\r\nWorld\r\n"
	got := ToVTT([]byte(srt))
	for _, want := range []string{"WEBVTT\n\n", "00:00:01.500 --> 00:00:03.000", "Hello\n", "00:00:04.000 --> 00:00:05.250"} {
		if !strings.Contains(got, want) {
			t.Errorf("vtt lacks %q:\n%s", want, got)
		}
	}
	if strings.Contains(got, "<font") || strings.Contains(got, "\r") {
		t.Errorf("not cleaned:\n%q", got)
	}
	if vtt := "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nHi\n"; ToVTT([]byte(vtt)) != vtt {
		t.Error("a VTT file must pass through unchanged")
	}
	if l1 := ToVTT([]byte("1\n00:00:01,000 --> 00:00:02,000\ncaf\xe9\n")); !strings.Contains(l1, "café") {
		t.Errorf("Latin-1 not converted: %q", l1)
	}
}

func TestTheaterFindsSubtitlesAndSearches(t *testing.T) {
	r := fakeremote.New()
	r.Put("Movies/Sample Film (2021)/Sample Film (2021).mp4", []byte("v"), t0, "")
	r.Put("Movies/Sample Film (2021)/Sample Film (2021).srt", []byte("1\n00:00:01,000 --> 00:00:02,000\nHi\n"), t0, "")
	r.Put("Movies/Sample Film (2021)/Sample Film (2021).fr.vtt", []byte("WEBVTT\n"), t0, "")
	r.Put("Movies/Other Film (2020)/Other Film (2020).mkv", []byte("v"), t0, "")
	r.Put("Movies/Show/Season 1/Show S01E01 Pilot.mp4", []byte("v"), t0, "")
	l := scanLib(t, KindTheater, r, "Movies")
	it, ok := l.Lookup("Movies/Sample Film (2021)/Sample Film (2021).mp4")
	if !ok || len(it.Subs) != 2 || it.Subs[0].Label != "Français" || it.Subs[1].Label != "Subtitles" {
		t.Fatalf("subs %+v", it.Subs)
	}
	if s, ok := l.Subtitle(it.Path, 0); !ok || !strings.HasSuffix(s.Path, ".fr.vtt") {
		t.Errorf("allow-list: %+v %v", s, ok)
	}
	if _, ok := l.Subtitle(it.Path, 2); ok {
		t.Error("an index past the list must be refused")
	}
	if _, ok := l.Subtitle("Movies/Other Film (2020)/Other Film (2020).mkv", 0); ok {
		t.Error("a video with no subtitles has none to serve")
	}
	if got := l.Search("sample", 10); len(got) != 1 {
		t.Errorf("search by title: %+v", got)
	}
	if got := l.Search("PILOT", 10); len(got) != 1 {
		t.Errorf("search by episode: %+v", got)
	}
	if got := l.Search("film", 10); len(got) != 2 {
		t.Errorf("search is case-insensitive substring: %d", len(got))
	}
}
