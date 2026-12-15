package rclone

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/config/obscure"
	"github.com/rclone/rclone/fs/hash"
)

// etagLie is the local backend, except every object reports an MD5 that is
// not the MD5 of its bytes — what a bucket whose ETag isn't a content MD5
// looks like from crypt's side.
func init() {
	fs.Register(&fs.RegInfo{
		Name: "etaglie",
		NewFs: func(ctx context.Context, name, root string, m configmap.Mapper) (fs.Fs, error) {
			f, err := local.NewFs(ctx, name, root, m)
			if f == nil {
				return nil, err
			}
			return &etagLieFs{Fs: f}, err
		},
	})
}

type etagLieFs struct{ fs.Fs }

type etagLieObject struct{ fs.Object }

func (f *etagLieFs) Hashes() hash.Set { return hash.NewHashSet(hash.MD5) }

func (f *etagLieFs) Put(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
	o, err := f.Fs.Put(ctx, in, src, options...)
	if o != nil {
		o = &etagLieObject{Object: o}
	}
	return o, err
}

func (f *etagLieFs) NewObject(ctx context.Context, remote string) (fs.Object, error) {
	o, err := f.Fs.NewObject(ctx, remote)
	if o != nil {
		o = &etagLieObject{Object: o}
	}
	return o, err
}

func (o *etagLieObject) Hash(ctx context.Context, t hash.Type) (string, error) {
	return "0123456789abcdef0123456789abcdef", nil
}

// setupCryptRemote defines crypt remote `name` over `under`:<dir> via env.
func setupCryptRemote(t *testing.T, name, under string) string {
	t.Helper()
	dir := t.TempDir()
	upper := strings.ToUpper(name)
	t.Setenv("RCLONE_CONFIG_"+upper+"_TYPE", "crypt")
	t.Setenv("RCLONE_CONFIG_"+upper+"_REMOTE", ":"+under+":"+dir)
	t.Setenv("RCLONE_CONFIG_"+upper+"_PASSWORD", obscure.MustObscure("enter-space-test"))
	return dir
}

func writeSource(t *testing.T, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "note.txt")
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func readBack(t *testing.T, remote string) string {
	t.Helper()
	dir := t.TempDir()
	dest := filepath.Join(dir, "out")
	if err := ReadFileStream(remote, dest, filepath.Join(dir, "progress")); err != nil {
		t.Fatalf("read back %s: %v", remote, err)
	}
	data, err := os.ReadFile(dest)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// A crypt remote whose storage reports true MD5s keeps its hash check and
// uploads on the first attempt — the stream path hashes what it sent.
func TestWriteFileStreamCryptHonestHashVerifies(t *testing.T) {
	setupCryptRemote(t, "honestcrypt", "local")
	src := writeSource(t, "7 bytes")
	progress := filepath.Join(t.TempDir(), "progress")

	if err := WriteFileStream(src, "honestcrypt:dir/note.txt", progress); err != nil {
		t.Fatalf("upload: %v", err)
	}
	if _, marked := cryptEtagUnverifiable.Load("honestcrypt:"); marked {
		t.Fatal("remote with matching hashes must keep its hash check")
	}
	if got := readBack(t, "honestcrypt:dir/note.txt"); got != "7 bytes" {
		t.Fatalf("read back %q", got)
	}
}

// A crypt remote whose storage never reports the ciphertext MD5 (non-MD5
// ETags) used to fail every upload with "encrypted hashes differ".
func TestWriteFileStreamCryptUnverifiableHashUploads(t *testing.T) {
	setupCryptRemote(t, "liecrypt", "etaglie")
	cryptEtagUnverifiable.Delete("liecrypt:")

	for i, content := range []string{"7 bytes", "second upload, already known"} {
		src := writeSource(t, content)
		progress := filepath.Join(t.TempDir(), "progress")
		if err := WriteFileStream(src, "liecrypt:dir/note.txt", progress); err != nil {
			t.Fatalf("upload %d: %v", i, err)
		}
		if _, marked := cryptEtagUnverifiable.Load("liecrypt:"); !marked {
			t.Fatalf("upload %d: remote not remembered", i)
		}
		if got := readBack(t, "liecrypt:dir/note.txt"); got != content {
			t.Fatalf("upload %d: read back %q", i, got)
		}
	}

	src := writeSource(t, "with backup")
	progress := filepath.Join(t.TempDir(), "progress")
	cryptEtagUnverifiable.Delete("liecrypt:")
	if err := WriteFileStreamWithBackup(src, "liecrypt:dir/note.txt", "", progress); err != nil {
		t.Fatalf("upload with backup: %v", err)
	}
	if got := readBack(t, "liecrypt:dir/note.txt"); got != "with backup" {
		t.Fatalf("read back %q", got)
	}
}

// badstore is the local backend, except it stores zeros in place of the last
// bytes of every upload and reports the MD5 of what it stored.
func init() {
	fs.Register(&fs.RegInfo{
		Name: "badstore",
		NewFs: func(ctx context.Context, name, root string, m configmap.Mapper) (fs.Fs, error) {
			f, err := local.NewFs(ctx, name, root, m)
			if f == nil {
				return nil, err
			}
			return &badStoreFs{Fs: f}, err
		},
	})
}

type badStoreFs struct{ fs.Fs }

type zeroTailReader struct {
	r    io.Reader
	size int64
	n    int64
}

func (z *zeroTailReader) Read(p []byte) (int, error) {
	n, err := z.r.Read(p)
	for i := 0; i < n; i++ {
		if z.n+int64(i) >= z.size-4 {
			p[i] = 0
		}
	}
	z.n += int64(n)
	return n, err
}

func (f *badStoreFs) Put(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
	return f.Fs.Put(ctx, &zeroTailReader{r: in, size: src.Size()}, src, options...)
}

func (f *badStoreFs) Hashes() hash.Set { return hash.NewHashSet(hash.MD5) }

// aliasRemote defines `name` as an alias for backend `under` rooted in a temp dir.
func aliasRemote(t *testing.T, name, under string) {
	t.Helper()
	upper := strings.ToUpper(name)
	t.Setenv("RCLONE_CONFIG_"+upper+"_TYPE", "alias")
	t.Setenv("RCLONE_CONFIG_"+upper+"_REMOTE", ":"+under+":"+t.TempDir())
}

// A plain remote whose hashes aren't content hashes (a bucket with non-MD5
// ETags) still uploads: the bytes are read back once and match.
func TestWriteFileStreamUnverifiableServiceHashUploads(t *testing.T) {
	aliasRemote(t, "lieplain", "etaglie")
	serviceHashUnverifiable.Delete("lieplain:")
	for i, content := range []string{"first", "second, hashes already known to lie"} {
		src := writeSource(t, content)
		if err := WriteFileStream(src, "lieplain:dir/note.txt", filepath.Join(t.TempDir(), "progress")); err != nil {
			t.Fatalf("upload %d: %v", i, err)
		}
		if _, marked := serviceHashUnverifiable.Load("lieplain:"); !marked {
			t.Fatalf("upload %d: remote not remembered", i)
		}
		if got := readBack(t, "lieplain:dir/note.txt"); got != content {
			t.Fatalf("upload %d: read back %q", i, got)
		}
	}
}

// A service that stores different bytes than it was sent fails the upload
// instead of reporting success.
func TestWriteFileStreamCorruptStoreFails(t *testing.T) {
	aliasRemote(t, "badplain", "badstore")
	src := writeSource(t, "line 1\nline 2\nline final\n")
	err := WriteFileStream(src, "badplain:dir/note.txt", filepath.Join(t.TempDir(), "progress"))
	if err == nil || !strings.Contains(err.Error(), "not verified") {
		t.Fatalf("want a verification error, got %v", err)
	}
}

// An honest remote verifies on the first attempt and keeps using its hashes.
func TestWriteFileStreamHonestHashVerifies(t *testing.T) {
	aliasRemote(t, "honestplain", "local")
	serviceHashUnverifiable.Delete("honestplain:")
	src := writeSource(t, "honest bytes")
	if err := WriteFileStream(src, "honestplain:dir/note.txt", filepath.Join(t.TempDir(), "progress")); err != nil {
		t.Fatalf("upload: %v", err)
	}
	if _, marked := serviceHashUnverifiable.Load("honestplain:"); marked {
		t.Fatal("an honest remote must keep its hash check")
	}
	if got := readBack(t, "honestplain:dir/note.txt"); got != "honest bytes" {
		t.Fatalf("read back %q", got)
	}
}
