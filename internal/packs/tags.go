package packs

import (
	"context"
	"strings"

	"github.com/dhowden/tag"
)

// Embedded tags (ID3 in mp3, MP4 atoms in m4a, Vorbis/FLAC comments) beat the
// folder names. Only formats that carry them are read, and only when the file
// is new or changed; every read is a couple of small ranged requests.
var tagExt = map[string]bool{"mp3": true, "m4a": true, "mp4": true, "flac": true, "ogg": true, "oga": true}

// tagWorkers is how many files are probed at once.
const tagWorkers = 6

// readTags fills the item's artist, album, title and track from its tags.
// It reports whether the file had any usable tag. A file with no tags, or a
// broken one, simply keeps the names taken from its folders.
func readTags(ctx context.Context, open Opener, fsName string, it *Item) bool {
	rf := NewRangeFile(ctx, open, fsName, it.Path, it.Size)
	defer func() { _ = rf.Close() }()
	m, err := tag.ReadFrom(rf)
	if err != nil || m == nil {
		return false
	}
	got := false
	if t := strings.TrimSpace(m.Title()); t != "" {
		it.Title, got = t, true
	}
	artist := strings.TrimSpace(m.AlbumArtist())
	if artist == "" {
		artist = strings.TrimSpace(m.Artist())
	}
	if artist != "" {
		it.Artist, got = artist, true
	}
	if a := strings.TrimSpace(m.Album()); a != "" {
		it.Album, got = a, true
	}
	if n, _ := m.Track(); n > 0 {
		it.Track, got = n, true
	}
	return got
}
