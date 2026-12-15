package packs

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/blaineam/enter-space/go/internal/rcl"
)

// The fake storage proves the logic; this proves the rc call shapes against
// rclone itself, on a local folder.
func TestAgainstRealRclone(t *testing.T) {
	root := t.TempDir()
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(os.MkdirAll(filepath.Join(root, "a", "deep"), 0o755))
	must(os.WriteFile(filepath.Join(root, "a", "one.bin"), []byte("same bytes"), 0o644))
	must(os.WriteFile(filepath.Join(root, "a", "deep", "two.bin"), []byte("same bytes"), 0o644))
	must(os.WriteFile(filepath.Join(root, "a", "other.bin"), []byte("different!"), 0o644))
	must(os.WriteFile(filepath.Join(root, "a", "p.png"), encPNG(pic(200, 150, 0)), 0o644))
	must(os.WriteFile(filepath.Join(root, "a", "p-small.png"), encPNG(pic(80, 60, 0)), 0o644))

	var c rcl.Caller = rcl.Local{}
	d := &Doppel{TempDir: t.TempDir()}
	d.Start(c, root, "", DoppelOptions{Visual: true})
	d.Wait()
	st := d.State()
	if !st.Done || st.Error != "" {
		t.Fatalf("state %+v", st)
	}
	kinds := map[string]int{}
	for _, g := range d.Groups("") {
		kinds[g.Kind]++
	}
	if kinds["exact"] != 1 || kinds["visual"] != 1 {
		t.Fatalf("groups %+v", d.Groups(""))
	}
	freed, err := d.Remove(context.Background(), c, []string{"a/deep/two.bin"})
	if err != nil || freed != 10 {
		t.Fatalf("freed=%d err=%v", freed, err)
	}
	if _, err := os.Stat(filepath.Join(root, "a", "deep", "two.bin")); !os.IsNotExist(err) {
		t.Fatal("file should be gone")
	}

	var in Inspector
	in.Start(c, root, "a")
	in.Wait()
	lv, ok := in.Level("", 20)
	if !ok || lv.Files != 4 || in.State().Done != true {
		t.Fatalf("inspector %+v %+v", lv, in.State())
	}
	if got := in.Forget("a/other.bin"); got != 10 {
		t.Errorf("forgot %d", got)
	}
	must(Delete(context.Background(), c, root, "a", true))
	if _, err := os.Stat(filepath.Join(root, "a")); !os.IsNotExist(err) {
		t.Fatal("purge should remove the folder")
	}
}

func TestRealRcloneRangeOpenAndLibrary(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "Band", "Album"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "Band", "Album", "01 - Song.mp3"), []byte("0123456789"), 0o644); err != nil {
		t.Fatal(err)
	}
	l := OpenLibrary(KindMusic, t.TempDir())
	l.Start(rcl.Local{}, rcl.Local{}, root, "")
	l.Wait()
	it, ok := l.Lookup("Band/Album/01 - Song.mp3")
	if !ok || it.Artist != "Band" || it.Track != 1 {
		t.Fatalf("index %+v ok=%v state=%+v", it, ok, l.State())
	}
	rf := NewRangeFile(context.Background(), rcl.Local{}, root, it.Path, it.Size)
	defer func() { _ = rf.Close() }()
	if _, err := rf.Seek(4, 0); err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 3)
	if n, _ := rf.Read(b); n != 3 || string(b) != "456" {
		t.Fatalf("range read %q", b)
	}
	if _, _, err := (rcl.Local{}).Open(context.Background(), root, "missing", 0, -1); err == nil {
		t.Error("missing file")
	}
	if rc, size, err := (rcl.Local{}).Open(context.Background(), root, it.Path, 2, 4); err != nil || size != 10 {
		t.Fatalf("open %v size=%d", err, size)
	} else {
		got, _ := io.ReadAll(rc)
		_ = rc.Close()
		if string(got) != "2345" {
			t.Errorf("bounded range %q", got)
		}
	}
}
