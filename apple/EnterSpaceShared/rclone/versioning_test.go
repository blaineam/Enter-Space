package rclone

import (
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"errors"
	"path"
	"testing"

	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/cache"
	"github.com/rclone/rclone/fs/config/configmap"
)

type backupItem struct {
	Path     string `json:"path"`
	Size     int64  `json:"size"`
	ModTime  string `json:"modTime"`
	IsDir    bool   `json:"isDir"`
	Hash     string `json:"hash"`
	HashKind string `json:"hashKind"`
}

func decodeBackupItems(t *testing.T, s string) map[string]backupItem {
	t.Helper()
	var items []backupItem
	if err := json.Unmarshal([]byte(s), &items); err != nil {
		t.Fatalf("backup listing is not valid JSON (%v): %s", err, s)
	}
	out := map[string]backupItem{}
	for _, it := range items {
		out[it.Path] = it
	}
	return out
}

func decodeChecked(t *testing.T, s string) (bool, map[string]backupItem) {
	t.Helper()
	var doc struct {
		Complete bool            `json:"complete"`
		Items    json.RawMessage `json:"items"`
	}
	if err := json.Unmarshal([]byte(s), &doc); err != nil {
		t.Fatalf("checked listing is not valid JSON (%v): %s", err, s)
	}
	return doc.Complete, decodeBackupItems(t, string(doc.Items))
}

func TestListBackupSnapshots(t *testing.T) {
	dir := localRemote(t, "snaps")
	writeLocal(t, dir, "top/.v/2024-01-15_10-00-00/a.txt", "aaaa")
	writeLocal(t, dir, "top/.v/2024-01-15_10-00-00/b.txt", "bb")
	writeLocal(t, dir, "top/.v/2024-02-01/c.txt", "c")
	writeLocal(t, dir, "top/.v/2024-02-01/sub/d.txt", "d")
	writeLocal(t, dir, "top/.v/15.03.2024/e.txt", "e") // only the caller's format
	writeLocal(t, dir, "top/.v/not-a-date/x.txt", "x")
	writeLocal(t, dir, "top/.v/2024-04-01", "a file named like a snapshot")

	out, err := ListBackupSnapshots("snaps:top/.v", "02.01.2006")
	if err != nil {
		t.Fatal(err)
	}
	var snaps []struct {
		Path      string `json:"path"`
		Timestamp string `json:"timestamp"`
		FileCount int    `json:"fileCount"`
		TotalSize int64  `json:"totalSize"`
	}
	if err := json.Unmarshal([]byte(out), &snaps); err != nil {
		t.Fatalf("not valid JSON (%v): %s", err, out)
	}
	got := map[string]string{}
	for _, s := range snaps {
		got[s.Path] = s.Timestamp
		switch s.Path {
		case "top/.v/2024-01-15_10-00-00":
			if s.FileCount != 2 || s.TotalSize != 6 {
				t.Errorf("%s: %+v", s.Path, s)
			}
		case "top/.v/2024-02-01":
			if s.FileCount != 2 || s.TotalSize != 1 { // a file and a folder
				t.Errorf("%s: %+v", s.Path, s)
			}
		}
	}
	want := map[string]string{
		"top/.v/2024-01-15_10-00-00": "2024-01-15T10:00:00Z",
		"top/.v/2024-02-01":          "2024-02-01T00:00:00Z",
		"top/.v/15.03.2024":          "2024-03-15T00:00:00Z",
	}
	if len(got) != len(want) {
		t.Fatalf("snapshots %v, want %v", got, want)
	}
	for p, ts := range want {
		if got[p] != ts {
			t.Errorf("%s: timestamp %q, want %q", p, got[p], ts)
		}
	}

	// No versioning folder yet: an empty list, not an error.
	if out, err := ListBackupSnapshots("snaps:top/.never", ""); err != nil || out != "[]" {
		t.Fatalf("missing dir: %q %v", out, err)
	}
}

func TestRestoreVersion(t *testing.T) {
	dir := localRemote(t, "restore")
	writeLocal(t, dir, "top/docs/a.txt", "current")
	writeLocal(t, dir, "top/.v/2024/docs/a.txt", "old")

	if err := RestoreVersion("restore:top/.v/2024/docs/a.txt", "restore:top/docs/a.txt", "restore:top/.safety/now"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/docs/a.txt", "old")
	mustExistLocal(t, dir, "top/.safety/now/docs/a.txt", "current")
	mustExistLocal(t, dir, "top/.v/2024/docs/a.txt", "old")

	// Original gone: restore without a safety copy.
	if err := RestoreVersion("restore:top/.v/2024/docs/a.txt", "restore:top/docs/gone.txt", "restore:top/.safety/again"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, "top/docs/gone.txt", "old")
	mustNotExistLocal(t, dir, "top/.safety/again")

	// Single-component original.
	writeLocal(t, dir, "root.txt", "root now")
	if err := RestoreVersion("restore:top/.v/2024/docs/a.txt", "restore:root.txt", "restore:.safety"); err != nil {
		t.Fatal(err)
	}
	mustExistLocal(t, dir, ".safety/root.txt", "root now")
	mustExistLocal(t, dir, "root.txt", "old")

	wantErr(t, RestoreVersion("restore:top/.v/none.txt", "restore:top/x.txt", "restore:s"), "failed to get backup object")
}

// The live-tree / snapshot walk: nested paths are kept relative to the
// snapshot, entries can be capped, and an unlistable folder makes the
// listing incomplete instead of silently short.
func TestListBackupContentsChecked(t *testing.T) {
	dir := localRemote(t, "walk")
	writeLocal(t, dir, "snap/a.txt", "a")
	writeLocal(t, dir, "snap/docs/b.txt", "bb")
	writeLocal(t, dir, "snap/docs/deep/c.txt", "ccc")

	out, err := ListBackupContentsChecked("walk:snap", 0, 30)
	if err != nil {
		t.Fatal(err)
	}
	complete, items := decodeChecked(t, out)
	if !complete || len(items) != 5 {
		t.Fatalf("complete=%t items=%v", complete, items)
	}
	if it := items["docs/deep/c.txt"]; it.Size != 3 || it.IsDir || it.ModTime == "" {
		t.Errorf("docs/deep/c.txt: %+v", it)
	}
	if it := items["docs/deep"]; !it.IsDir {
		t.Errorf("docs/deep: %+v", it)
	}
	// local is a SlowHash backend: hashing would re-read every file.
	if it := items["a.txt"]; it.Hash != "" || it.HashKind != "" {
		t.Errorf("local listing hashed a file: %+v", it)
	}

	out, err = ListBackupContentsChecked("walk:snap", 2, 0)
	if err != nil {
		t.Fatal(err)
	}
	// The cap stops the walk early. (It can overshoot by the folders on the
	// current path: a folder's own entry is written after its children.)
	if complete, items := decodeChecked(t, out); complete || len(items) < 2 || len(items) >= 5 {
		t.Fatalf("capped at 2: complete=%t items=%v", complete, items)
	}

	_, err = ListBackupContentsChecked("walk:nosnap", 0, 0)
	wantErr(t, err, "failed to list backup contents")

	// local skips a folder it has no permission to read, so a folder that
	// fails to list comes from the brokenlist wrapper.
	brokenDir := t.TempDir()
	writeLocal(t, brokenDir, "snap/ok.txt", "ok")
	writeLocal(t, brokenDir, "snap/fine/f.txt", "f")
	writeLocal(t, brokenDir, "snap/broken/lost.txt", "lost")
	t.Setenv("RCLONE_CONFIG_WALKBROKEN_TYPE", "alias")
	t.Setenv("RCLONE_CONFIG_WALKBROKEN_REMOTE", ":brokenlist:"+brokenDir)
	t.Cleanup(func() { cache.Clear() })
	out, err = ListBackupContentsChecked("walkbroken:snap", 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	complete, items = decodeChecked(t, out)
	if complete {
		t.Fatal("an unlistable folder must make the listing incomplete")
	}
	for _, p := range []string{"ok.txt", "fine/f.txt", "broken"} {
		if _, ok := items[p]; !ok {
			t.Errorf("%s missing; the rest of the tree is still listed: %v", p, items)
		}
	}
	if _, ok := items["broken/lost.txt"]; ok {
		t.Error("listed a file inside the folder that failed to list")
	}
}

// brokenlist is the local backend, except listing any folder named "broken"
// fails — a folder the destination refuses to list.
func init() {
	fs.Register(&fs.RegInfo{
		Name: "brokenlist",
		NewFs: func(ctx context.Context, name, root string, m configmap.Mapper) (fs.Fs, error) {
			f, err := local.NewFs(ctx, name, root, m)
			if f == nil {
				return nil, err
			}
			return &brokenListFs{Fs: f}, err
		},
	})
}

type brokenListFs struct{ fs.Fs }

func (f *brokenListFs) List(ctx context.Context, dir string) (fs.DirEntries, error) {
	if path.Base(dir) == "broken" {
		return nil, errors.New("permission denied by the test remote")
	}
	return f.Fs.List(ctx, dir)
}

// Backends that return a checksum with the listing (S3, B2, the memory
// backend) get it recorded, so restore drills can compare content.
func TestListBackupContentsRecordsFreeHashes(t *testing.T) {
	memoryRemote(t, "hashmem")
	content := "hash me"
	if err := CopyTo(writeSource(t, content), "hashmem:bkt/snap/dir/f.txt"); err != nil {
		t.Fatal(err)
	}
	out, err := ListBackupContents("hashmem:bkt/snap")
	if err != nil {
		t.Fatal(err)
	}
	sum := md5.Sum([]byte(content))
	it, ok := decodeBackupItems(t, out)["dir/f.txt"]
	if !ok || it.HashKind != "md5" || it.Hash != hex.EncodeToString(sum[:]) {
		t.Fatalf("dir/f.txt: %+v (in %s)", it, out)
	}
}
