package engine_test

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/lib/encoder"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

var ctx = context.Background()

type rig struct {
	t     *testing.T
	root  string
	local *memLocal
	e     *engine.Engine
	store *engine.Store
}

func newRig(t *testing.T, mod ...func(*engine.Config)) *rig {
	root := t.TempDir()
	f, err := fs.NewFs(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	store, err := engine.OpenStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	local := newLocal(t)
	c := engine.Config{Fs: f, Local: local, Store: store, Encoding: encoder.Base, Device: "PC",
		Now: func() time.Time { return time.Date(2031, 5, 4, 13, 7, 0, 0, time.UTC) }}
	for _, m := range mod {
		m(&c)
	}
	r := &rig{t: t, root: root, local: local, e: engine.New(c), store: store}
	local.fetch = func(rel string) ([]byte, error) {
		var b bytes.Buffer
		err := r.e.Fetch(ctx, rel, -1, 0, -1, 4096, 1<<20, func(_ int64, p []byte) error { b.Write(p); return nil })
		return b.Bytes(), err
	}
	return r
}

var serverClock = time.Date(2029, 1, 1, 0, 0, 0, 0, time.UTC)

// put writes a file on the server as another computer would.
func (r *rig) put(rel, content string) {
	r.t.Helper()
	p := filepath.Join(r.root, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		r.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		r.t.Fatal(err)
	}
	serverClock = serverClock.Add(time.Hour)
	if err := os.Chtimes(p, serverClock, serverClock); err != nil {
		r.t.Fatal(err)
	}
}

// server returns every file on the server and its content.
func (r *rig) server() map[string]string {
	out := map[string]string{}
	_ = filepath.Walk(r.root, func(p string, info os.FileInfo, err error) error {
		if err == nil && !info.IsDir() {
			b, _ := os.ReadFile(p)
			rel, _ := filepath.Rel(r.root, p)
			out[filepath.ToSlash(rel)] = string(b)
		}
		return nil
	})
	return out
}

func (r *rig) wantServer(want map[string]string) {
	r.t.Helper()
	got := r.server()
	if len(got) != len(want) {
		r.t.Fatalf("server has %v, want %v", got, want)
	}
	for k, v := range want {
		if got[k] != v {
			r.t.Fatalf("server has %v, want %v", got, want)
		}
	}
}

func (r *rig) wantLocal(names ...string) {
	r.t.Helper()
	if got := strings.Join(r.local.names(), "|"); got != strings.Join(names, "|") {
		r.t.Fatalf("local has %q, want %q", got, strings.Join(names, "|"))
	}
}

func (r *rig) pull() {
	r.t.Helper()
	if err := r.e.PullAll(ctx); err != nil {
		r.t.Fatal(err)
	}
}

func (r *rig) push() {
	r.t.Helper()
	if _, err := r.e.PushAll(ctx); err != nil {
		r.t.Fatal(err)
	}
	if st := r.e.Status(); len(st.Errors) > 0 {
		r.t.Fatalf("sync errors: %v", st.Errors)
	}
}

// open lists a folder the first time, as Explorer does.
func (r *rig) open(dir string) {
	r.t.Helper()
	shown, err := r.e.Populate(ctx, dir)
	if err != nil {
		r.t.Fatal(err)
	}
	if _, err := r.local.Create(dir, shown); err != nil {
		r.t.Fatal(err)
	}
	r.e.Populated(dir, shown)
}

func TestShowsServerWithoutDownloading(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.put("docs/b.txt", "bravo")
	r.open("")
	r.wantLocal("a.txt", "docs")
	if r.local.nodes["a.txt"].onDisk {
		t.Fatal("downloaded without being asked")
	}
	r.open("docs")
	if got := r.local.read("docs/b.txt"); got != "bravo" {
		t.Fatalf("read %q", got)
	}
}

func TestLocalEditsReachTheServer(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "one")
	r.open("")
	r.local.read("a.txt")
	r.local.write("a.txt", "two, edited here")
	r.local.write("new.txt", "brand new")
	r.local.mkdir("folder")
	r.local.write("folder/inner.txt", "inner")
	r.local.write("~$a.docx", "lock file")
	r.local.write("scratch.tmp", "scratch")
	r.push()
	r.wantServer(map[string]string{"a.txt": "two, edited here", "new.txt": "brand new", "folder/inner.txt": "inner"})
	// Nothing left to do, and a refresh changes nothing.
	r.pull()
	r.push()
	r.wantServer(map[string]string{"a.txt": "two, edited here", "new.txt": "brand new", "folder/inner.txt": "inner"})
	if r.local.nodes["a.txt"].state != engine.StateSynced {
		t.Fatal("not marked synced")
	}
}

func TestMissingLocallyIsNeverADelete(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.put("d/b.txt", "bravo")
	r.open("")
	r.open("d")
	// The folder is wiped without Windows reporting any delete.
	r.local.nodes = map[string]*node{}
	for range 3 {
		r.push()
		r.pull()
	}
	r.wantServer(map[string]string{"a.txt": "alpha", "d/b.txt": "bravo"})
	// Put back; the folder fills again when it's next opened.
	r.wantLocal("a.txt", "d")
	r.open("d")
	r.wantLocal("a.txt", "d", "d/b.txt")
}

func TestServerDeleteNeedsTwoListings(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.put("keep.txt", "k")
	r.open("")
	_ = os.Remove(filepath.Join(r.root, "a.txt"))
	r.pull()
	r.wantLocal("a.txt", "keep.txt")
	r.pull()
	r.wantLocal("keep.txt")
}

func TestUnreachableServerRemovesNothing(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.open("")
	r.local.read("a.txt")
	if err := os.RemoveAll(r.root); err != nil {
		t.Fatal(err)
	}
	for range 4 {
		if err := r.e.PullAll(ctx); err == nil {
			t.Fatal("listing a missing remote succeeded")
		}
	}
	r.wantLocal("a.txt")
}

func TestServerDeleteKeepsUnsentEdits(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.open("")
	r.local.read("a.txt")
	r.local.write("a.txt", "edited here")
	_ = os.Remove(filepath.Join(r.root, "a.txt"))
	r.pull()
	r.pull()
	r.pull()
	if r.local.read("a.txt") != "edited here" {
		t.Fatal("lost the edit")
	}
	r.push()
	r.wantServer(map[string]string{"a.txt": "edited here"})
}

func TestServerFolderDeleteKeepsUnsentFiles(t *testing.T) {
	r := newRig(t)
	r.put("d/old.txt", "old")
	r.open("")
	r.open("d")
	r.local.write("d/unsent.txt", "not uploaded yet")
	_ = os.RemoveAll(filepath.Join(r.root, "d"))
	r.pull()
	r.pull()
	r.wantLocal("d", "d/unsent.txt")
	r.push()
	r.wantServer(map[string]string{"d/unsent.txt": "not uploaded yet"})
}

func TestServerFolderDeleteRemovesSyncedTree(t *testing.T) {
	r := newRig(t)
	r.put("d/e/f.txt", "deep")
	r.put("keep.txt", "k")
	r.open("")
	r.open("d")
	r.open("d/e")
	_ = os.RemoveAll(filepath.Join(r.root, "d"))
	r.pull()
	r.pull()
	r.wantLocal("keep.txt")
	r.push()
	r.wantServer(map[string]string{"keep.txt": "k"})
}

func TestBothSidesChangedKeepsBoth(t *testing.T) {
	r := newRig(t)
	r.put("report.txt", "original")
	r.open("")
	r.local.read("report.txt")
	r.local.write("report.txt", "my version")
	r.put("report.txt", "their version, longer")
	r.push()
	aside := "report (conflict, PC 2031-05-04 13.07).txt"
	r.wantServer(map[string]string{"report.txt": "their version, longer", aside: "my version"})
	r.wantLocal(aside, "report.txt")
	if r.local.read("report.txt") != "their version, longer" || r.local.read(aside) != "my version" {
		t.Fatal("wrong content")
	}
}

// Word and many editors save by replacing the file with a new one.
func TestReplacedFileUploadsAsAnEdit(t *testing.T) {
	r := newRig(t)
	r.put("doc.txt", "v1")
	r.open("")
	delete(r.local.nodes, "doc.txt")
	r.local.write("doc.txt", "v2 saved over")
	r.push()
	r.wantServer(map[string]string{"doc.txt": "v2 saved over"})
}

func TestUnknownLocalFileNeverOverwritesDifferentServerFile(t *testing.T) {
	r := newRig(t)
	r.local.write("a.txt", "mine")
	r.put("a.txt", "theirs!")
	r.push()
	got := r.server()
	if got["a.txt"] != "theirs!" || len(got) != 2 {
		t.Fatalf("server %v", got)
	}
}

func TestIdenticalFileIsAdoptedNotDuplicated(t *testing.T) {
	r := newRig(t)
	r.local.write("a.txt", "same")
	r.put("a.txt", "same")
	r.push()
	r.wantServer(map[string]string{"a.txt": "same"})
	r.wantLocal("a.txt")
}

func TestEditDuringUploadIsSentAfterwards(t *testing.T) {
	r := newRig(t)
	r.local.write("a.txt", "first")
	once := false
	r.local.onClose = func(rel string) {
		if !once {
			once = true
			r.local.write(rel, "second, written mid-upload")
		}
	}
	again, err := r.e.PushAll(ctx)
	if err != nil || !again {
		t.Fatalf("again=%v err=%v", again, err)
	}
	r.push()
	r.wantServer(map[string]string{"a.txt": "second, written mid-upload"}) // and no conflict copy
}

func TestRefreshOnlyTouchesSyncedFiles(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "one")
	r.open("")
	r.local.read("a.txt")
	r.put("a.txt", "two two")
	r.pull()
	if r.local.nodes["a.txt"].onDisk {
		t.Fatal("kept stale content")
	}
	if r.local.read("a.txt") != "two two" {
		t.Fatal("stale")
	}
}

func TestStaleDownloadIsRefused(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "one")
	r.open("")
	r.put("a.txt", "a different length")
	err := r.local.Download("a.txt")
	if !errors.Is(err, engine.ErrStale) {
		t.Fatalf("got %v", err)
	}
}

func TestDeleteFromExplorer(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.put("d/b.txt", "bravo")
	r.open("")
	r.open("d")
	// A folder with something in it is never removed in one go.
	if err := r.e.Delete(ctx, "d", true); !errors.Is(err, engine.ErrNotEmpty) {
		t.Fatalf("non-empty folder: %v", err)
	}
	if err := r.e.Delete(ctx, "d/b.txt", false); err != nil {
		t.Fatal(err)
	}
	if err := r.e.Delete(ctx, "d", true); err != nil {
		t.Fatal(err)
	}
	r.wantServer(map[string]string{"a.txt": "alpha"})
	// Changed elsewhere since it was shown: refused.
	r.put("a.txt", "changed by someone else")
	if err := r.e.Delete(ctx, "a.txt", false); !errors.Is(err, engine.ErrRemoteChanged) {
		t.Fatalf("stale delete: %v", err)
	}
	r.wantServer(map[string]string{"a.txt": "changed by someone else"})
}

func TestRenameFromExplorer(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.put("other.txt", "other")
	r.put("d/b.txt", "bravo")
	r.open("")
	r.open("d")
	move := func(from, to string, dir bool) {
		t.Helper()
		if err := r.e.Rename(ctx, from, to, dir); err != nil {
			t.Fatal(err)
		}
		for k, n := range r.local.nodes {
			if k == from || strings.HasPrefix(k, from+"/") {
				delete(r.local.nodes, k)
				r.local.nodes[to+strings.TrimPrefix(k, from)] = n
			}
		}
		r.e.Settled(from, to)
	}
	move("a.txt", "A2.txt", false)
	move("d", "e", true)
	r.wantServer(map[string]string{"A2.txt": "alpha", "other.txt": "other", "e/b.txt": "bravo"})
	move("A2.txt", "a2.txt", false) // capitals only
	r.wantServer(map[string]string{"a2.txt": "alpha", "other.txt": "other", "e/b.txt": "bravo"})
	r.pull()
	r.pull()
	r.push()
	r.wantServer(map[string]string{"a2.txt": "alpha", "other.txt": "other", "e/b.txt": "bravo"})
	r.wantLocal("a2.txt", "e", "e/b.txt", "other.txt")
	// Replacing a file someone else changed is refused.
	r.put("other.txt", "changed elsewhere")
	if err := r.e.Rename(ctx, "a2.txt", "other.txt", false); !errors.Is(err, engine.ErrExists) {
		t.Fatalf("got %v", err)
	}
}

// Office: rename doc → ~backup.tmp, rename ~new.tmp → doc, delete backup.
func TestOfficeStyleSaveKeepsTheServerCopyUntilUpload(t *testing.T) {
	r := newRig(t)
	r.put("doc.docx", "version one")
	r.open("")
	r.local.read("doc.docx")
	r.local.write("~new.tmp", "version two")
	if err := r.e.Rename(ctx, "doc.docx", "~old.tmp", false); err != nil {
		t.Fatal(err)
	}
	r.local.nodes["~old.tmp"] = r.local.nodes["doc.docx"]
	delete(r.local.nodes, "doc.docx")
	r.wantServer(map[string]string{"doc.docx": "version one"})
	if err := r.e.Rename(ctx, "~new.tmp", "doc.docx", false); err != nil {
		t.Fatal(err)
	}
	r.local.nodes["doc.docx"] = r.local.nodes["~new.tmp"]
	delete(r.local.nodes, "~new.tmp")
	r.e.Settled("~new.tmp", "doc.docx")
	if err := r.e.Delete(ctx, "~old.tmp", false); err != nil {
		t.Fatal(err)
	}
	delete(r.local.nodes, "~old.tmp")
	r.push()
	// One plain edit: no conflict copy, nothing lost.
	r.wantServer(map[string]string{"doc.docx": "version two"})
}

func TestReadOnly(t *testing.T) {
	r := newRig(t, func(c *engine.Config) { c.ReadOnly = true })
	r.put("a.txt", "alpha")
	r.open("")
	r.local.write("new.txt", "x")
	r.push()
	if err := r.e.Delete(ctx, "a.txt", false); !errors.Is(err, engine.ErrReadOnly) {
		t.Fatalf("delete: %v", err)
	}
	if err := r.e.Rename(ctx, "a.txt", "b.txt", false); !errors.Is(err, engine.ErrReadOnly) {
		t.Fatalf("rename: %v", err)
	}
	r.wantServer(map[string]string{"a.txt": "alpha"})
}

func TestPins(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.open("")
	r.local.nodes["a.txt"].pin = engine.PinKeep
	r.push()
	if !r.local.nodes["a.txt"].onDisk {
		t.Fatal("not downloaded")
	}
	r.local.nodes["a.txt"].pin = engine.PinOnline
	r.push()
	if r.local.nodes["a.txt"].onDisk {
		t.Fatal("not released")
	}
}

// With the records gone (damaged file), nothing may be deleted or doubled.
func TestLostRecordsNeverDelete(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.put("gone.txt", "was here")
	r.open("")
	r.local.read("gone.txt")
	p := filepath.Join(t.TempDir(), "s.json")
	if err := os.WriteFile(p, []byte("{ not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	s, err := engine.OpenStore(p)
	if err != nil || len(s.ListedDirs()) != 0 {
		t.Fatalf("damaged store: %v", err)
	}
	fsys, err := fs.NewFs(ctx, r.root)
	if err != nil {
		t.Fatal(err)
	}
	r.e = engine.New(engine.Config{Fs: fsys, Local: r.local, Store: s, Encoding: encoder.Base})
	if err := r.e.Delete(ctx, "a.txt", false); !errors.Is(err, engine.ErrRemoteChanged) {
		t.Fatalf("a delete without a record must be refused, got %v", err)
	}
	_ = os.Remove(filepath.Join(r.root, "gone.txt"))
	r.pull()
	r.pull()
	r.pull()
	// Without a record it can't be known the server removed it: kept, and
	// sent back because its content is here.
	r.push()
	r.wantServer(map[string]string{"a.txt": "alpha", "gone.txt": "was here"})
}

func TestStoreSurvivesRestart(t *testing.T) {
	p := filepath.Join(t.TempDir(), "s.json")
	s, err := engine.OpenStore(p)
	if err != nil {
		t.Fatal(err)
	}
	s.Put("d", engine.Record{Dir: true, Listed: true})
	s.Put("d/f", engine.Record{Print: "1"})
	s.Move("d", "e")
	if err := s.Save(); err != nil {
		t.Fatal(err)
	}
	s, err = engine.OpenStore(p)
	if err != nil {
		t.Fatal(err)
	}
	if r, ok := s.Get("e/f"); !ok || r.Print != "1" || strings.Join(s.ListedDirs(), ",") != "e" {
		t.Fatalf("%v %v %v", r, ok, s.ListedDirs())
	}
}

func TestFetchRanges(t *testing.T) {
	r := newRig(t)
	data := strings.Repeat("0123456789", 5000)
	r.put("big.bin", data)
	r.open("")
	var got bytes.Buffer
	first := int64(-1)
	err := r.e.Fetch(ctx, "big.bin", int64(len(data)), 5000, 100, 4096, 10000, func(off int64, b []byte) error {
		if first < 0 {
			first = off
		}
		if off%4096 != 0 || len(b)%4096 != 0 && off+int64(len(b)) != int64(len(data)) {
			t.Fatalf("unaligned chunk %d+%d", off, len(b))
		}
		got.Write(b)
		return nil
	})
	if err != nil || first != 4096 || got.String() != data[4096:8192] {
		t.Fatalf("%v first=%d len=%d", err, first, got.Len())
	}
}

// A sync that runs between Windows asking to delete and the file actually
// going must not send it back.
func TestNoResurrectionWhileWindowsFinishesADelete(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.open("")
	r.local.read("a.txt")
	if err := r.e.Delete(ctx, "a.txt", false); err != nil {
		t.Fatal(err)
	}
	r.push() // the file is still here
	r.pull()
	r.wantServer(map[string]string{})
	delete(r.local.nodes, "a.txt")
	r.e.Settled("a.txt")
	// The same name can be used again at once.
	r.local.write("a.txt", "a new one")
	r.push()
	r.wantServer(map[string]string{"a.txt": "a new one"})
}

func TestNoResurrectionWhileWindowsFinishesARename(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.open("")
	r.local.read("a.txt")
	if err := r.e.Rename(ctx, "a.txt", "b.txt", false); err != nil {
		t.Fatal(err)
	}
	r.push() // Windows hasn't renamed it yet
	r.pull() // and the new name mustn't be created in its way
	r.wantLocal("a.txt")
	r.wantServer(map[string]string{"b.txt": "alpha"})
}

func TestRefreshDuringAnOfficeSaveDoesNotPutTheOriginalBack(t *testing.T) {
	r := newRig(t)
	r.put("doc.docx", "version one")
	r.open("")
	if err := r.e.Rename(ctx, "doc.docx", "~old.tmp", false); err != nil {
		t.Fatal(err)
	}
	delete(r.local.nodes, "doc.docx")
	r.pull()
	r.wantLocal()
}

// slow blocks an upload until released.
type slow struct {
	*memLocal
	started, release chan struct{}
}

func (s slow) Open(rel string) (engine.Source, error) {
	src, err := s.memLocal.Open(rel)
	if rel == "big.bin" {
		close(s.started)
		<-s.release
	}
	return src, err
}

// Explorer gives a delete or a folder about a minute: neither may wait for an
// upload of something else.
func TestUploadDoesNotBlockOtherWork(t *testing.T) {
	var s slow
	r := newRig(t, func(c *engine.Config) {
		s = slow{c.Local.(*memLocal), make(chan struct{}), make(chan struct{})}
		c.Local = s
	})
	r.put("other.txt", "o")
	r.put("d/x.txt", "x")
	r.open("")
	r.local.write("big.bin", "pretend this is huge")
	pushed := make(chan error, 1)
	go func() { _, err := r.e.PushAll(ctx); pushed <- err }()
	<-s.started
	quick, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := r.e.Delete(quick, "other.txt", false); err != nil {
		t.Fatal(err)
	}
	if _, err := r.e.Populate(quick, "d"); err != nil {
		t.Fatal(err)
	}
	// The file being sent can't be deleted under the upload.
	short, stop := context.WithTimeout(ctx, 200*time.Millisecond)
	defer stop()
	if err := r.e.Delete(short, "big.bin", false); !errors.Is(err, engine.ErrBusy) {
		t.Fatalf("delete during upload: %v", err)
	}
	close(s.release)
	if err := <-pushed; err != nil {
		t.Fatal(err)
	}
}
