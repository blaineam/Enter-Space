package rclone

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Names that are legal on macOS and on most remotes but need escaping in
// JSON. One of them in a folder used to make the whole listing unparseable
// for the Swift side, i.e. the folder showed up empty or failed to open.
// (Control characters are covered on the memory backend below: the local
// backend maps them to Unicode control pictures itself.)
var awkwardNames = []string{`quote"d.txt`, `back\slash.txt`, "plain & <simple>.txt"}

func TestListingsAreValidJSONForAwkwardNames(t *testing.T) {
	dir := localRemote(t, "lsjson")
	for _, n := range awkwardNames {
		writeLocal(t, dir, "d/"+n, n)
	}
	writeLocal(t, dir, "d/sub/inner.txt", "inner")
	check := func(t *testing.T, got map[string]listEntry) {
		t.Helper()
		for _, n := range awkwardNames {
			e, ok := got[n]
			if !ok {
				t.Errorf("%q missing from listing", n)
				continue
			}
			if e.IsDir || e.Size != int64(len(n)) || e.ModTime == "" {
				t.Errorf("%q: %+v", n, e)
			}
		}
		if sub, ok := got["sub"]; !ok || !sub.IsDir || sub.ModTime == "" {
			t.Errorf("sub: %+v (present=%t)", sub, ok)
		}
	}

	t.Run("ListPaginated", func(t *testing.T) {
		out, err := ListPaginated("lsjson:d", 100)
		if err != nil {
			t.Fatal(err)
		}
		check(t, decodeList(t, out))
	})
	t.Run("ListPaginatedAll", func(t *testing.T) {
		out, err := ListPaginatedAll("lsjson:d", 100)
		if err != nil {
			t.Fatal(err)
		}
		check(t, decodeList(t, out))
	})
	t.Run("ListPaginatedToFile", func(t *testing.T) {
		home := t.TempDir()
		t.Setenv("HOME", home)
		t.Setenv("GOGC", os.Getenv("GOGC")) // ListPaginatedToFile sets it
		p, err := ListPaginatedToFile("lsjson:d")
		if err != nil {
			t.Fatal(err)
		}
		if filepath.Dir(p) != home {
			t.Fatalf("list file %s not in HOME", p)
		}
		f, err := os.Open(p)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		got := map[string]listEntry{}
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			var e listEntry
			if err := json.Unmarshal(sc.Bytes(), &e); err != nil {
				t.Fatalf("JSONL line is not valid JSON (%v): %s", err, sc.Text())
			}
			got[e.Name] = e
		}
		if len(got) != len(awkwardNames)+1 {
			t.Fatalf("%d lines, want %d", len(got), len(awkwardNames)+1)
		}
		check(t, got)
	})
	t.Run("GetFileInfo", func(t *testing.T) {
		for _, n := range awkwardNames {
			out, err := GetFileInfo("lsjson:d/" + n)
			if err != nil {
				t.Fatal(err)
			}
			var info struct {
				Exists bool   `json:"exists"`
				Name   string `json:"name"`
				Size   int64  `json:"size"`
			}
			if err := json.Unmarshal([]byte(out), &info); err != nil {
				t.Fatalf("GetFileInfo(%q) is not valid JSON (%v): %s", n, err, out)
			}
			if !info.Exists || info.Name != n || info.Size != int64(len(n)) {
				t.Fatalf("GetFileInfo(%q) = %+v", n, info)
			}
		}
	})
	t.Run("ListBackupContents", func(t *testing.T) {
		out, err := ListBackupContents("lsjson:d")
		if err != nil {
			t.Fatal(err)
		}
		got := decodeBackupItems(t, out)
		for _, n := range awkwardNames {
			if _, ok := got[n]; !ok {
				t.Errorf("%q missing", n)
			}
		}
		if _, ok := got["sub/inner.txt"]; !ok {
			t.Errorf("nested path missing: %v", got)
		}
	})
}

// Bucket backends keep control characters in key names as they are.
func TestListingsEscapeControlCharacters(t *testing.T) {
	memoryRemote(t, "ctlmem")
	names := []string{"new\nline.txt", "tab\there.txt"}
	for _, n := range names {
		if err := CopyTo(writeSource(t, n), "ctlmem:bkt/d/"+n); err != nil {
			t.Fatal(err)
		}
	}
	for _, list := range []func() (string, error){
		func() (string, error) { return ListPaginated("ctlmem:bkt/d", 10) },
		func() (string, error) { return ListPaginatedAll("ctlmem:bkt/d", 10) },
	} {
		out, err := list()
		if err != nil {
			t.Fatal(err)
		}
		got := decodeList(t, out)
		for _, n := range names {
			if _, ok := got[n]; !ok {
				t.Errorf("%q missing from %s", n, out)
			}
		}
	}
	out, err := ListBackupContents("ctlmem:bkt/d")
	if err != nil {
		t.Fatal(err)
	}
	if got := decodeBackupItems(t, out); len(got) != len(names) {
		t.Fatalf("backup listing %v", got)
	}
	info, err := GetFileInfo("ctlmem:bkt/d/" + names[0])
	if err != nil {
		t.Fatal(err)
	}
	var fi struct{ Name string }
	if err := json.Unmarshal([]byte(info), &fi); err != nil || fi.Name != names[0] {
		t.Fatalf("GetFileInfo: %v %s", err, info)
	}
}

func TestListPaginatedLimitsAndErrors(t *testing.T) {
	dir := localRemote(t, "lspage")
	for _, n := range []string{"a", "b", "c", "d", "e"} {
		writeLocal(t, dir, "many/"+n+".txt", n)
	}
	out, err := ListPaginated("lspage:many", 3)
	if err != nil {
		t.Fatal(err)
	}
	if got := decodeList(t, out); len(got) != 3 {
		t.Fatalf("maxItems 3 returned %d entries", len(got))
	}
	out, err = ListPaginatedAll("lspage:many", 2)
	if err != nil {
		t.Fatal(err)
	}
	if got := decodeList(t, out); len(got) != 5 {
		t.Fatalf("ListPaginatedAll returned %d entries, want all 5", len(got))
	}
	if out, err := ListPaginated("lspage:", 10); err != nil || len(decodeList(t, out)) != 1 {
		t.Fatalf("root listing: %v %s", err, out)
	}

	_, err = ListPaginated("lspage:missing", 10)
	wantErr(t, err, "failed to list")
	_, err = ListPaginatedAll("lspage:missing", 10)
	wantErr(t, err, "failed to list")

	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("GOGC", os.Getenv("GOGC"))
	_, err = ListPaginatedToFile("lspage:missing")
	wantErr(t, err, "failed to list")
	if left, _ := os.ReadDir(home); len(left) != 0 {
		t.Fatalf("failed listing left %v behind", left)
	}
	t.Setenv("HOME", "")
	_, err = ListPaginatedToFile("lspage:many")
	wantErr(t, err, "HOME environment variable not set")
}

func TestReadFileStreamProgressAndErrors(t *testing.T) {
	dir := localRemote(t, "rdstream")
	writeLocal(t, dir, "docs/r.txt", "read me")
	out := t.TempDir()
	progress := filepath.Join(out, "progress")
	if err := ReadFileStream("rdstream:docs/r.txt", filepath.Join(out, "r.txt"), progress); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, out, "r.txt", "read me")
	mustExistLocal(t, out, "progress", "docs/r.txt|7|7|100.0")

	wantErr(t, ReadFileStream("rdstream:docs/none.txt", filepath.Join(out, "x"), progress), "failed to get object")
	wantErr(t, ReadFileStream("rdstream:docs/r.txt", filepath.Join(out, "no-dir", "x"), progress), "failed to create destination file")
}

func TestWriteFileStreamErrors(t *testing.T) {
	localRemote(t, "wrerr")
	progress := filepath.Join(t.TempDir(), "progress")
	wantErr(t, WriteFileStream(filepath.Join(t.TempDir(), "absent"), "wrerr:x.txt", progress), "failed to open source file")
	wantErr(t, WriteFileStreamWithBackup(filepath.Join(t.TempDir(), "absent"), "wrerr:x.txt", "", progress), "failed to open source file")
}

// Versioning on overwrite: the file being replaced is copied into the
// backup dir at its path below the top-level folder, then replaced.
func TestWriteFileStreamWithBackupVersionsExisting(t *testing.T) {
	dir := localRemote(t, "wrbak")
	writeLocal(t, dir, "top/docs/n.txt", "old")
	src := writeSource(t, "new contents")
	if err := WriteFileStreamWithBackup(src, "wrbak:top/docs/n.txt", "wrbak:top/.top-versioning/2024-01-15", filepath.Join(t.TempDir(), "p")); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/docs/n.txt", "new contents")
	mustExistLocal(t, dir, "top/.top-versioning/2024-01-15/docs/n.txt", "old")

	// A malformed backup dir is refused before anything is overwritten.
	err := WriteFileStreamWithBackup(writeSource(t, "newer"), "wrbak:top/docs/n.txt", "no-colon", filepath.Join(t.TempDir(), "p"))
	wantErr(t, err, "invalid backup dir format")
	mustExistLocal(t, dir, "top/docs/n.txt", "new contents")
}

func TestMkDir(t *testing.T) {
	dir := localRemote(t, "mkd")
	if err := MkDir("mkd:a/b/c"); err != nil {
		t.Fatal(err)
	}
	if fi, err := os.Stat(filepath.Join(dir, "a/b/c")); err != nil || !fi.IsDir() {
		t.Fatalf("directory not created: %v", err)
	}
	if err := MkDir("mkd:a/b/c"); err != nil {
		t.Fatalf("MkDir on an existing dir: %v", err)
	}
	writeLocal(t, dir, "file", "x")
	if err := MkDir("mkd:file/sub"); err == nil {
		t.Fatal("MkDir below a file must fail")
	}
}

func TestDeleteFileLocal(t *testing.T) {
	dir := localRemote(t, "dellocal")
	writeLocal(t, dir, "a/one.txt", "1")
	writeLocal(t, dir, "a/two.txt", "2")
	writeLocal(t, dir, "b/deep/three.txt", "3")

	if err := DeleteFile("dellocal:a/one.txt", false); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "a/one.txt")
	mustExistLocal(t, dir, "a/two.txt", "2")

	// A real folder answers "is a directory" to a file delete; RemoteFiles
	// then retries as a folder delete.
	wantErr(t, DeleteFile("dellocal:b", false), "directory")
	if err := DeleteFile("dellocal:b", true); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "b")

	wantErr(t, DeleteFile("dellocal:a/none.txt", false), "not found")
	wantErr(t, DeleteFile("dellocal:nodir", true), "failed to delete")
}

func TestDeleteFileWithBackupLocal(t *testing.T) {
	dir := localRemote(t, "delbak")
	writeLocal(t, dir, "top/docs/a.txt", "a")
	writeLocal(t, dir, "top/b.txt", "b")
	writeLocal(t, dir, "top/c.txt", "c")
	writeLocal(t, dir, "top/folder/x.txt", "x")

	if err := DeleteFileWithBackup("delbak:top/docs/a.txt", "delbak:top/.v/2024", false); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "top/docs/a.txt")
	mustExistLocal(t, dir, "top/.v/2024/docs/a.txt", "a")

	// No backup dir: just a delete.
	if err := DeleteFileWithBackup("delbak:top/b.txt", "", false); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "top/b.txt")

	// A backup remote that doesn't exist doesn't block the delete.
	if err := DeleteFileWithBackup("delbak:top/c.txt", "delnosuchremote:v", false); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "top/c.txt")

	// A malformed backup dir is refused and the file is kept.
	writeLocal(t, dir, "top/keep.txt", "k")
	wantErr(t, DeleteFileWithBackup("delbak:top/keep.txt", "nocolon", false), "invalid backup dir format")
	mustExistLocal(t, dir, "top/keep.txt", "k")

	// Folders are purged, never backed up.
	if err := DeleteFileWithBackup("delbak:top/folder", "delbak:top/.v/2024", true); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "top/folder")
	mustNotExistLocal(t, dir, "top/.v/2024/folder")
	wantErr(t, DeleteFileWithBackup("delbak:top/folder", "", true), "failed to purge directory")
}

func TestRenameFileLocal(t *testing.T) {
	dir := localRemote(t, "mvlocal")
	writeLocal(t, dir, "a.txt", "a")
	writeLocal(t, dir, "folder/x.txt", "x")
	writeLocal(t, dir, "folder/sub/y.txt", "y")

	if err := RenameFile("mvlocal:a.txt", "mvlocal:moved/b.txt"); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "a.txt")
	mustExistLocal(t, dir, "moved/b.txt", "a")

	// Same remote: one DirMove.
	if err := RenameFile("mvlocal:folder", "mvlocal:renamed"); err != nil {
		t.Fatal(err)
	}
	mustNotExistLocal(t, dir, "folder")
	mustExistLocal(t, dir, "renamed/sub/y.txt", "y")

	// Into an existing folder DirMove refuses; the per-item walk merges.
	writeLocal(t, dir, "src2/m.txt", "m")
	writeLocal(t, dir, "src2/deeper/n.txt", "n")
	writeLocal(t, dir, "dst2/already.txt", "already")
	if err := RenameFile("mvlocal:src2", "mvlocal:dst2"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "dst2/m.txt", "m")
	mustExistLocal(t, dir, "dst2/deeper/n.txt", "n")
	mustExistLocal(t, dir, "dst2/already.txt", "already")
	mustNotExistLocal(t, dir, "src2")
}

// A folder move between two remotes walks the tree item by item.
func TestRenameFileAcrossRemotes(t *testing.T) {
	from := localRemote(t, "mvfrom")
	to := localRemote(t, "mvto")
	writeLocal(t, from, "proj/a.txt", "a")
	writeLocal(t, from, "proj/lib/b.txt", "b")
	if err := RenameFile("mvfrom:proj", "mvto:imported/proj"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, to, "imported/proj/a.txt", "a")
	mustExistLocal(t, to, "imported/proj/lib/b.txt", "b")
	mustNotExistLocal(t, from, "proj")
}

// Renaming something that isn't there reports "source not found" — and must
// not leave an empty folder at the destination as a side effect.
func TestRenameFileMissingSource(t *testing.T) {
	dir := localRemote(t, "mvmiss")
	writeLocal(t, dir, "other.txt", "o")
	wantErr(t, RenameFile("mvmiss:ghost", "mvmiss:phantom"), "source not found")
	mustNotExistLocal(t, dir, "phantom")
	wantErr(t, RenameFileWithBackup("mvmiss:ghost", "mvmiss:phantom2", "mvmiss:.v"), "source not found")
	mustNotExistLocal(t, dir, "phantom2")
}

func TestRenameFileWithBackupLocal(t *testing.T) {
	dir := localRemote(t, "mvbak")
	writeLocal(t, dir, "top/new.txt", "new")
	writeLocal(t, dir, "top/docs/target.txt", "old target")

	if err := RenameFileWithBackup("mvbak:top/new.txt", "mvbak:top/docs/target.txt", "mvbak:top/.v/2024"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/docs/target.txt", "new")
	mustExistLocal(t, dir, "top/.v/2024/docs/target.txt", "old target")
	mustNotExistLocal(t, dir, "top/new.txt")

	// Destination absent: no backup, plain move.
	writeLocal(t, dir, "top/x.txt", "x")
	if err := RenameFileWithBackup("mvbak:top/x.txt", "mvbak:top/y.txt", "mvbak:top/.v/2025"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/y.txt", "x")
	mustNotExistLocal(t, dir, "top/.v/2025")

	// No backup dir at all.
	if err := RenameFileWithBackup("mvbak:top/y.txt", "mvbak:top/z.txt", ""); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/z.txt", "x")

	// Unusable backup remote: the move still happens.
	writeLocal(t, dir, "top/w.txt", "w")
	if err := RenameFileWithBackup("mvbak:top/w.txt", "mvbak:top/z.txt", "mvnosuchremote:v"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/z.txt", "w")

	// Malformed backup dir with an existing destination: refused, untouched.
	writeLocal(t, dir, "top/v.txt", "v")
	wantErr(t, RenameFileWithBackup("mvbak:top/v.txt", "mvbak:top/z.txt", "nocolon"), "invalid backup dir format")
	mustExistLocal(t, dir, "top/z.txt", "w")
	mustExistLocal(t, dir, "top/v.txt", "v")
}

func TestCopyFileIntoDirectory(t *testing.T) {
	dir := localRemote(t, "cpdir")
	writeLocal(t, dir, "src/a.txt", "a")
	if err := CopyFile("cpdir:src/a.txt", "cpdir:dst/"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "dst/a.txt", "a")
	mustExistLocal(t, dir, "src/a.txt", "a")
	if err := CopyFile("cpdir:src/a.txt", "cpdir:dst2"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "dst2/a.txt", "a")
	wantErr(t, CopyFile("cpdir:src/none.txt", "cpdir:dst/"), "failed to get source object")
}

func TestCopyToEveryDirection(t *testing.T) {
	dir := localRemote(t, "cpto")
	plainDir := t.TempDir()
	local := writeLocal(t, plainDir, "upload.txt", "from disk")

	// local → remote, parents created
	if err := CopyTo(local, "cpto:deep/er/up.txt"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "deep/er/up.txt", "from disk")
	// remote → remote
	if err := CopyTo("cpto:deep/er/up.txt", "cpto:copy.txt"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "copy.txt", "from disk")
	// remote → local, parents created
	if err := CopyTo("cpto:copy.txt", filepath.Join(plainDir, "x", "y", "down.txt")); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, plainDir, "x/y/down.txt", "from disk")
	// local → local
	if err := CopyTo(local, filepath.Join(plainDir, "dup.txt")); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, plainDir, "dup.txt", "from disk")

	wantErr(t, CopyTo(filepath.Join(plainDir, "absent.txt"), "cpto:z.txt"), "failed to get source object")
	wantErr(t, CopyTo("cpto:absent.txt", "cpto:z.txt"), "failed to get source object")
	blocker := writeLocal(t, plainDir, "blocker", "file")
	wantErr(t, CopyTo(local, filepath.Join(blocker, "sub", "f.txt")), "failed to create destination directory")
}

func TestCopyFileWithBackupLocal(t *testing.T) {
	dir := localRemote(t, "cpbak")
	writeLocal(t, dir, "top/src.txt", "v2")
	writeLocal(t, dir, "top/docs/dst.txt", "v1")

	if err := CopyFileWithBackup("cpbak:top/src.txt", "cpbak:top/docs/dst.txt", "cpbak:top/.v/2024"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/docs/dst.txt", "v2")
	mustExistLocal(t, dir, "top/.v/2024/docs/dst.txt", "v1")
	mustExistLocal(t, dir, "top/src.txt", "v2")

	// Single-component destination: backed up under its own name.
	writeLocal(t, dir, "root.txt", "r1")
	if err := CopyFileWithBackup("cpbak:top/src.txt", "cpbak:root.txt", "cpbak:.v/2024"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, ".v/2024/root.txt", "r1")
	mustExistLocal(t, dir, "root.txt", "v2")

	// New destination: nothing to back up.
	if err := CopyFileWithBackup("cpbak:top/src.txt", "cpbak:top/fresh.txt", "cpbak:top/.v/2025"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/fresh.txt", "v2")
	mustNotExistLocal(t, dir, "top/.v/2025")

	// Empty backup dir → plain CopyTo.
	if err := CopyFileWithBackup("cpbak:top/src.txt", "cpbak:top/plain.txt", ""); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/plain.txt", "v2")

	// Unusable backup remote: the copy still happens.
	writeLocal(t, dir, "top/src.txt", "v3")
	if err := CopyFileWithBackup("cpbak:top/src.txt", "cpbak:top/plain.txt", "cpnosuchremote:v"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/plain.txt", "v3")

	wantErr(t, CopyFileWithBackup("cpbak:top/src.txt", "cpbak:top/plain.txt", "nocolon"), "invalid backup dir format")
	wantErr(t, CopyFileWithBackup("cpbak:top/src.txt", "nocolon", "cpbak:v"), "invalid destination path format")
}

func TestCopyWithBackupLocal(t *testing.T) {
	dir := localRemote(t, "cwb")
	writeLocal(t, dir, "s/new.txt", "new")
	writeLocal(t, dir, "d/sub/file.txt", "old")

	if err := CopyWithBackup("cwb:s/new.txt", "cwb:d/sub/file.txt", "cwb:bk/2024"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "d/sub/file.txt", "new")
	mustExistLocal(t, dir, "bk/2024/file.txt", "old") // flat: file name only

	if err := CopyWithBackup("cwb:s/new.txt", "cwb:d/other.txt", "cwb:bk/2025"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "d/other.txt", "new")
	mustNotExistLocal(t, dir, "bk/2025")

	wantErr(t, CopyWithBackup("cwb:s/none.txt", "cwb:d/x.txt", "cwb:bk/x"), "failed to get source object")
	wantErr(t, CopyWithBackup("cwb:s/new.txt", "cwb:d/x.txt", "nocolon"), "missing colon")
}

// Every entry point, handed a remote that isn't configured, fails with the
// config error rather than succeeding or panicking.
func TestUnknownRemoteErrors(t *testing.T) {
	dir := localRemote(t, "known")
	writeLocal(t, dir, "f.txt", "f")
	src := writeSource(t, "x")
	progress := filepath.Join(t.TempDir(), "p")
	const bad = "esnosuchremote:"
	for name, call := range map[string]func() error{
		"ListPaginated":              func() error { _, err := ListPaginated(bad+"d", 1); return err },
		"ListPaginatedAll":           func() error { _, err := ListPaginatedAll(bad+"d", 1); return err },
		"ListPaginatedToFile":        func() error { _, err := ListPaginatedToFile(bad + "d"); return err },
		"ReadFileStream":             func() error { return ReadFileStream(bad+"f", filepath.Join(t.TempDir(), "o"), progress) },
		"WriteFileStream":            func() error { return WriteFileStream(src, bad+"f", progress) },
		"WriteFileStreamWithBackup":  func() error { return WriteFileStreamWithBackup(src, bad+"f", bad+"v", progress) },
		"WriteFileStreamBadBackupFs": func() error { return WriteFileStreamWithBackup(src, "known:f.txt", bad+"v", progress) },
		"RenameFile src":             func() error { return RenameFile(bad+"a", "known:b") },
		"RenameFile dst":             func() error { return RenameFile("known:f.txt", bad+"b") },
		"RenameFileWithBackup":       func() error { return RenameFileWithBackup("known:f.txt", bad+"b", bad+"v") },
		"DeleteFile":                 func() error { return DeleteFile(bad+"f", false) },
		"DeleteFileWithBackup":       func() error { return DeleteFileWithBackup(bad+"f", "", false) },
		"MkDir":                      func() error { return MkDir(bad + "d") },
		"GeneratePublicLink":         func() error { _, err := GeneratePublicLink(bad+"f", "", false); return err },
		"ListBackupSnapshots":        func() error { _, err := ListBackupSnapshots(bad+"v", ""); return err },
		"CopyWithBackup src":         func() error { return CopyWithBackup(bad+"a", "known:b", "known:v") },
		"CopyWithBackup dst":         func() error { return CopyWithBackup("known:f.txt", bad+"b", "known:v") },
		"CopyWithBackup backup":      func() error { return CopyWithBackup("known:f.txt", "known:b", bad+"v") },
		"CopyFile src":               func() error { return CopyFile(bad+"a", "known:b") },
		"CopyFile dst":               func() error { return CopyFile("known:f.txt", bad+"b") },
		"CopyFileWithBackup":         func() error { return CopyFileWithBackup("known:f.txt", bad+"b", "known:v") },
		"CopyTo src":                 func() error { return CopyTo(bad+"a", "known:b") },
		"CopyTo dst":                 func() error { return CopyTo("known:f.txt", bad+"b") },
		"RestoreVersion backup":      func() error { return RestoreVersion(bad+"a", "known:b", "known:s") },
		"RestoreVersion original":    func() error { return RestoreVersion("known:f.txt", bad+"b", "known:s") },
		"RestoreVersion safety":      func() error { return RestoreVersion("known:f.txt", "known:b", bad+"s") },
		"ListBackupContents":         func() error { _, err := ListBackupContents(bad + "s"); return err },
		"GetFileInfo":                func() error { _, err := GetFileInfo(bad + "f"); return err },
	} {
		t.Run(name, func(t *testing.T) {
			wantErr(t, call(), "didn't find section in config file")
		})
	}
	mustExistLocal(t, dir, "f.txt", "f")
}

// Paths without a "remote:" prefix are refused by the functions that parse
// the colon themselves.
func TestMalformedPathErrors(t *testing.T) {
	progress := filepath.Join(t.TempDir(), "p")
	for name, call := range map[string]func() error{
		"ListPaginated":             func() error { _, err := ListPaginated("nocolon", 1); return err },
		"WriteFileStreamWithBackup": func() error { return WriteFileStreamWithBackup(writeSource(t, "x"), "nocolon", "", progress) },
		"DeleteFileWithBackup":      func() error { return DeleteFileWithBackup("nocolon", "", false) },
		"GeneratePublicLink":        func() error { _, err := GeneratePublicLink("nocolon", "", false); return err },
		"ListBackupSnapshots":       func() error { _, err := ListBackupSnapshots("nocolon", ""); return err },
		"CopyWithBackup":            func() error { return CopyWithBackup("a", "b:", "c:") },
		"CopyFile":                  func() error { return CopyFile("a:", "b") },
		"RestoreVersion":            func() error { return RestoreVersion("a:", "b:", "c") },
		"ListBackupContents":        func() error { _, err := ListBackupContents("nocolon"); return err },
		"ListBackupContentsChecked": func() error { _, err := ListBackupContentsChecked("nocolon", 0, 0); return err },
		"GetFileInfo":               func() error { _, err := GetFileInfo("nocolon"); return err },
	} {
		t.Run(name, func(t *testing.T) {
			err := call()
			if err == nil || !(strings.Contains(err.Error(), "invalid") || strings.Contains(err.Error(), "missing colon")) {
				t.Fatalf("want a malformed-path error, got %v", err)
			}
		})
	}
}

func TestSplitFsRootAndPath(t *testing.T) {
	for _, tc := range []struct{ in, fs, rel string }{
		{"remote:", "remote:", ""},
		{"remote:a/b/c.txt", "remote:", "a/b/c.txt"},
		{"remote:/a/b/", "remote:", "a/b"},
		{"/local/dir/file.txt", "/local/dir/", "file.txt"},
		{"/local/with:colon/file", "/local/with:colon/", "file"},
	} {
		fsName, rel := splitFsRootAndPath(tc.in)
		if fsName != tc.fs || rel != tc.rel {
			t.Errorf("splitFsRootAndPath(%q) = %q, %q; want %q, %q", tc.in, fsName, rel, tc.fs, tc.rel)
		}
	}
	if _, _, ok := splitRemoteRoot("no-colon"); ok {
		t.Error("splitRemoteRoot accepted a path with no remote")
	}
}
