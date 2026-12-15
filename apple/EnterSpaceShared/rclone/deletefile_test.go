package rclone

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	_ "github.com/rclone/rclone/backend/memory"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/cache"
	"github.com/rclone/rclone/fs/config/obscure"
)

// memory is a bucket backend like S3: folders are only key prefixes.
func setupBucketRemotes(t *testing.T, name string) (plain, crypted string) {
	t.Helper()
	upper := strings.ToUpper(name)
	t.Setenv("RCLONE_CONFIG_"+upper+"_TYPE", "memory")
	t.Setenv("RCLONE_CONFIG_"+upper+"CRYPT_TYPE", "crypt")
	t.Setenv("RCLONE_CONFIG_"+upper+"CRYPT_REMOTE", name+":vault")
	t.Setenv("RCLONE_CONFIG_"+upper+"CRYPT_PASSWORD", obscure.MustObscure("enter-space-test"))
	return name + ":", name + "crypt:"
}

func upload(t *testing.T, remotePath, content string) {
	t.Helper()
	if err := WriteFileStream(writeSource(t, content), remotePath, filepath.Join(t.TempDir(), "progress")); err != nil {
		t.Fatalf("upload %s: %v", remotePath, err)
	}
}

func exists(t *testing.T, remote, path string) bool {
	t.Helper()
	f, err := cache.Get(context.Background(), remote)
	if err != nil {
		t.Fatal(err)
	}
	_, err = f.NewObject(context.Background(), path)
	if err != nil && !errors.Is(err, fs.ErrorObjectNotFound) {
		t.Fatalf("lookup %s%s: %v", remote, path, err)
	}
	return err == nil
}

// fileproviderd sends a Finder `rm -r` as one delete of the folder, and
// RemoteFiles.delete asks for a file delete first. On a bucket remote that
// used to answer "object not found" (read as "already gone") and leave
// every file in the folder behind.
func TestDeleteFileFolderOnBucketRemote(t *testing.T) {
	plain, crypted := setupBucketRemotes(t, "bucketdel")
	for _, remote := range []string{plain + "bkt/", crypted} {
		t.Run(remote, func(t *testing.T) {
			upload(t, remote+"trip/a.txt", "a")
			upload(t, remote+"trip/day1/b.txt", "b")
			upload(t, remote+"keep.txt", "keep")

			if err := DeleteFile(remote+"trip", false); err != nil {
				t.Fatalf("delete folder: %v", err)
			}
			if exists(t, remote, "trip/a.txt") || exists(t, remote, "trip/day1/b.txt") {
				t.Fatal("folder contents survived the delete")
			}
			if !exists(t, remote, "keep.txt") {
				t.Fatal("sibling was deleted")
			}

			upload(t, remote+"trip2/a.txt", "a")
			if err := DeleteFileWithBackup(remote+"trip2", "", false); err != nil {
				t.Fatalf("delete folder with backup: %v", err)
			}
			if exists(t, remote, "trip2/a.txt") {
				t.Fatal("folder contents survived DeleteFileWithBackup")
			}
		})
	}
}

// A path that is neither a file nor a folder still reports "not found",
// which RemoteFiles.delete treats as already deleted.
func TestDeleteFileMissingStillNotFound(t *testing.T) {
	plain, _ := setupBucketRemotes(t, "bucketmiss")
	upload(t, plain+"bkt/other.txt", "x")
	for name, err := range map[string]error{
		"DeleteFile":           DeleteFile(plain+"bkt/missing.txt", false),
		"DeleteFileWithBackup": DeleteFileWithBackup(plain+"bkt/missing.txt", "", false),
	} {
		if err == nil || !strings.Contains(err.Error(), "not found") {
			t.Fatalf("%s: want a not-found error, got %v", name, err)
		}
	}
	if !exists(t, plain, "bkt/other.txt") {
		t.Fatal("unrelated file was deleted")
	}
}

// A plain file delete still deletes exactly that file.
func TestDeleteFileSingleFileOnBucketRemote(t *testing.T) {
	_, crypted := setupBucketRemotes(t, "bucketone")
	upload(t, crypted+"dir/a.txt", "a")
	upload(t, crypted+"dir/b.txt", "b")
	if err := DeleteFile(crypted+"dir/a.txt", false); err != nil {
		t.Fatal(err)
	}
	if exists(t, crypted, "dir/a.txt") || !exists(t, crypted, "dir/b.txt") {
		t.Fatal("wrong file deleted")
	}
}
