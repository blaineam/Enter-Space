package rclone

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/cache"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/lib/oauthutil"
	"github.com/rclone/rclone/lib/scryptcache"
)

func TestTuneMemory(t *testing.T) {
	oldLimit := debug.SetMemoryLimit(-1) // -1 reads without changing
	oldGC := debug.SetGCPercent(100)
	debug.SetGCPercent(oldGC)
	t.Cleanup(func() {
		debug.SetMemoryLimit(oldLimit)
		debug.SetGCPercent(oldGC)
	})

	TuneMemory(4096, 80)
	if got := debug.SetMemoryLimit(-1); got != 4096<<20 {
		t.Fatalf("memory limit %d, want %d", got, int64(4096)<<20)
	}
	if got := debug.SetGCPercent(80); got != 80 {
		t.Fatalf("GC percent %d, want 80", got)
	}

	// Zero means "leave it alone".
	TuneMemory(0, 0)
	if got := debug.SetMemoryLimit(-1); got != 4096<<20 {
		t.Fatalf("TuneMemory(0, 0) changed the memory limit to %d", got)
	}
	if got := debug.SetGCPercent(80); got != 80 {
		t.Fatalf("TuneMemory(0, 0) changed GC percent to %d", got)
	}
}

func TestAuthStatePassThrough(t *testing.T) {
	t.Cleanup(oauthutil.ClearPendingAuthURL)
	StartAuthURLCapture()
	if got := GetAuthState(); got != "" {
		t.Fatalf("pending URL after StartAuthURLCapture: %q", got)
	}
	oauthutil.SetPendingAuthURL("http://127.0.0.1:53682/auth?state=test")
	if got := GetAuthState(); got != "http://127.0.0.1:53682/auth?state=test" {
		t.Fatalf("GetAuthState %q", got)
	}
	ClearAuthState()
	if got := GetAuthState(); got != "" {
		t.Fatalf("pending URL after ClearAuthState: %q", got)
	}
	StopAuthURLCapture()
	if CancelPendingAuth() {
		t.Fatal("CancelPendingAuth reported a cancel with no flow in progress")
	}
}

// The scrypt key cache the main app fills for the File Provider: a crypt
// remote's derived key lands in the cache dir encrypted with the shared
// password, survives a password roll via ReencryptScryptCache, and is
// dropped as stale by ValidateAndCleanScryptCache under an unknown password.
func TestScryptCacheLifecycle(t *testing.T) {
	t.Cleanup(func() {
		scryptcache.SetCacheDir("")
		scryptcache.SetEncryptionPassword("")
		scryptcache.SetSlimBuild(false)
	})
	cacheDir := t.TempDir()

	// No cache dir: nothing to do, and re-encryption says so.
	scryptcache.SetCacheDir("")
	if got := ValidateAndCleanScryptCache(); got != "0,0" {
		t.Fatalf("no cache dir: %s", got)
	}
	wantErr(t, ReencryptScryptCache("a", "b"), "cache directory not set")

	InitScryptCache(cacheDir, "shared-one")
	state := GetScryptCacheDebugState()
	if !strings.Contains(state, cacheDir) || !strings.Contains(state, "hasEncryptionPassword=true") || !strings.Contains(state, "isSlimBuild=false") {
		t.Fatalf("debug state %s", state)
	}
	if err := ReencryptScryptCache("shared-one", "shared-one"); err != nil {
		t.Fatalf("re-encrypting an empty cache: %v", err)
	}

	// A fresh crypt remote derives its key once and caches it.
	name := fmt.Sprintf("scryptcrypt%d", time.Now().UnixNano())
	setupCryptRemote(t, name, "local")
	if err := CopyTo(writeSource(t, "secret"), name+":f.txt"); err != nil {
		t.Fatal(err)
	}
	keys, _ := filepath.Glob(filepath.Join(cacheDir, "scrypt_cache", "*.key"))
	if len(keys) == 0 {
		t.Fatalf("no cached key written; state %s", GetScryptCacheDebugState())
	}
	n := len(keys)
	if got := ValidateAndCleanScryptCache(); got != fmt.Sprintf("%d,0", n) {
		t.Fatalf("validate under the right password: %s", got)
	}

	if err := ReencryptScryptCache("shared-one", "shared-two"); err != nil {
		t.Fatal(err)
	}
	if got := ValidateAndCleanScryptCache(); got != fmt.Sprintf("%d,0", n) {
		t.Fatalf("validate after the roll: %s", got)
	}

	InitScryptCache(cacheDir, "someone-else")
	if got := ValidateAndCleanScryptCache(); got != fmt.Sprintf("0,%d", n) {
		t.Fatalf("validate under an unknown password: %s", got)
	}
	if left, _ := filepath.Glob(filepath.Join(cacheDir, "scrypt_cache", "*.key")); len(left) != 0 {
		t.Fatalf("stale keys kept: %v", left)
	}
}

// linkfs is the local backend plus a PublicLink feature, standing in for the
// providers that can share (Drive, Dropbox, pCloud...).
func init() {
	fs.Register(&fs.RegInfo{
		Name: "linkfs",
		NewFs: func(ctx context.Context, name, root string, m configmap.Mapper) (fs.Fs, error) {
			if root == "" {
				root = os.TempDir()
			}
			f, err := local.NewFs(ctx, name, root, m)
			if f == nil {
				return nil, err
			}
			lf := &linkFs{Fs: f}
			lf.features = (&fs.Features{}).Fill(ctx, lf)
			return lf, err
		},
	})
}

type linkFs struct {
	fs.Fs
	features *fs.Features
}

func (f *linkFs) Features() *fs.Features { return f.features }

func (f *linkFs) PublicLink(ctx context.Context, remote string, expire fs.Duration, unlink bool) (string, error) {
	if unlink {
		return "", nil
	}
	return fmt.Sprintf("https://share.invalid/%s?expire=%s", remote, time.Duration(expire)), nil
}

func TestPublicLinks(t *testing.T) {
	t.Setenv("RCLONE_CONFIG_LINKY_TYPE", "linkfs")
	localRemote(t, "nolinks")
	t.Cleanup(func() { cache.ClearConfig("linky") })

	if !SupportsPublicLink("linky") || !SupportsPublicLink("linky:") {
		t.Fatal("linkfs remote must support public links")
	}
	if SupportsPublicLink("nolinks:") {
		t.Fatal("local remote doesn't support public links")
	}
	if SupportsPublicLink("linknosuchremote") {
		t.Fatal("an unknown remote doesn't support public links")
	}

	for _, tc := range []struct {
		expire, wantExpire, errSubstr string
	}{
		{"", "0s", ""},
		{"90m", "1h30m0s", ""},
		{"7d", "168h0m0s", ""},
		{"xd", "", "invalid expiration format"},
		{"soon", "", "invalid expiration format"},
	} {
		t.Run("expire="+tc.expire, func(t *testing.T) {
			url, err := GeneratePublicLink("linky:docs/a.pdf", tc.expire, false)
			if tc.errSubstr != "" {
				wantErr(t, err, tc.errSubstr)
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if want := "https://share.invalid/docs/a.pdf?expire=" + tc.wantExpire; url != want {
				t.Fatalf("link %q, want %q", url, want)
			}
		})
	}
	if url, err := GeneratePublicLink("linky:docs/a.pdf", "", true); err != nil || url != "" {
		t.Fatalf("unlink: %q %v", url, err)
	}
	_, err := GeneratePublicLink("nolinks:x", "", false)
	wantErr(t, err, "failed to generate public link")
}
