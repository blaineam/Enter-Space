package rclone

import "testing"

// Bucket remotes have no DirMove, so a folder rename walks the folder. The
// walk lists from the remote root, where an entry's Remote() is its whole
// path; appending that to the destination nested the old path inside the
// new folder (dst/old/path/file) instead of renaming it.
func TestRenameFileFolderOnBucketRemote(t *testing.T) {
	plain, crypted := setupBucketRemotes(t, "bucketmv")
	for _, remote := range []string{plain + "bkt/", crypted} {
		t.Run(remote, func(t *testing.T) {
			upload(t, remote+"top/old/a.txt", "a")
			upload(t, remote+"top/old/sub/b.txt", "b")

			if err := RenameFile(remote+"top/old", remote+"top/new"); err != nil {
				t.Fatalf("rename: %v", err)
			}
			for _, p := range []string{"top/new/a.txt", "top/new/sub/b.txt"} {
				if !exists(t, remote, p) {
					t.Errorf("%s missing after rename", p)
				}
			}
			for _, p := range []string{"top/old/a.txt", "top/old/sub/b.txt", "top/new/top/old/a.txt", "top/new/top/old/sub/b.txt"} {
				if exists(t, remote, p) {
					t.Errorf("%s exists after rename", p)
				}
			}

			if err := RenameFile(remote+"top/new", remote+"elsewhere/moved"); err != nil {
				t.Fatalf("move: %v", err)
			}
			for _, p := range []string{"elsewhere/moved/a.txt", "elsewhere/moved/sub/b.txt"} {
				if !exists(t, remote, p) {
					t.Errorf("%s missing after move", p)
				}
			}
			if got := readBack(t, remote+"elsewhere/moved/sub/b.txt"); got != "b" {
				t.Errorf("moved content %q", got)
			}
		})
	}
}
