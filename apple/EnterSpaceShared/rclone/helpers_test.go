package rclone

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/cache"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configfile"
)

// TestMain points rclone at a config file that does not exist in a temp dir,
// so nothing in this package can ever read (or, via SaveConfig, write) a real
// rclone.conf — whatever RCLONE_CONFIG says and whatever is in $HOME. Remotes
// come from RCLONE_CONFIG_<NAME>_* env vars or from temp config files that
// individual tests load explicitly.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "es-bridge-test")
	if err != nil {
		panic(err)
	}
	if err := config.SetConfigPath(filepath.Join(dir, "absent.conf")); err != nil {
		panic(err)
	}
	configfile.Install()
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

// globalEnv is every environment variable StartRC / LoadConfig / the config
// loader write process-wide.
var globalEnv = append([]string{
	"RCLONE_ICLOUD_MATERIALIZE", "RCLONE_USE_MMAP", "RCLONE_COPY_LINKS",
	"RCLONE_BUFFER_SIZE", "RCLONE_LIST_CUTOFF", "RCLONE_MULTI_THREAD_STREAMS",
	"RCLONE_MAX_BUFFER_MEMORY", "RCLONE_B2_UPLOAD_CUTOFF", "RCLONE_S3_UPLOAD_CUTOFF",
	"RCLONE_MODIFY_WINDOW", "RCLONE_LOG_FILE", "RCLONE_LOG_LEVEL",
	"RCLONE_CONFIG_PASS", "RCLONE_ASK_PASSWORD", "RCLONE_CONFIG_DIR",
	"TMPDIR", "HOME", "GOMAXPROCS",
}, fpeOnlyEnv...)

// keepEnv snapshots k for the test: whatever the code under test does to it,
// it is restored (or unset again) when the test ends.
func keepEnv(t *testing.T, k string) {
	t.Helper()
	v, had := os.LookupEnv(k)
	t.Setenv(k, v)
	if !had {
		_ = os.Unsetenv(k)
	}
}

// isolateGlobals undoes, at the end of the test, everything LoadConfig /
// StartRC / EncryptConfig change process-wide: env vars, the global option
// blocks built from them, GOMAXPROCS, the config file in use, the config
// encryption key and the Fs cache. extraEnv names any other variables the
// test (or a customEnvVars JSON it passes) sets.
func isolateGlobals(t *testing.T, extraEnv ...string) {
	t.Helper()
	origPath := config.GetConfigPath()
	procs := runtime.GOMAXPROCS(0)
	// Registered before the env snapshots, so it runs after they are restored
	// (cleanups run last-in first-out).
	t.Cleanup(func() {
		runtime.GOMAXPROCS(procs)
		_ = fs.GlobalOptionsInit()
		config.ClearConfigPassword()
		configMu.Lock()
		_ = config.SetConfigPath(origPath)
		configfile.Install()
		configMu.Unlock()
		cache.Clear()
	})
	for _, k := range append(append([]string{}, globalEnv...), extraEnv...) {
		keepEnv(t, k)
	}
}

// localRemote defines remote `name` as an alias for a fresh temp dir and
// returns the dir. The cached Fs is dropped at the end of the test so a
// later run (-count) never reuses one rooted at a deleted dir.
func localRemote(t *testing.T, name string) string {
	t.Helper()
	dir := t.TempDir()
	upper := strings.ToUpper(name)
	t.Setenv("RCLONE_CONFIG_"+upper+"_TYPE", "alias")
	t.Setenv("RCLONE_CONFIG_"+upper+"_REMOTE", dir)
	cache.ClearConfig(name)
	t.Cleanup(func() { cache.ClearConfig(name) })
	return dir
}

// memoryRemote defines remote `name` as an in-memory bucket store.
func memoryRemote(t *testing.T, name string) {
	t.Helper()
	t.Setenv("RCLONE_CONFIG_"+strings.ToUpper(name)+"_TYPE", "memory")
	cache.ClearConfig(name)
	t.Cleanup(func() { cache.ClearConfig(name) })
}

// writeLocal creates dir/rel with content, making parent dirs.
func writeLocal(t *testing.T, dir, rel, content string) string {
	t.Helper()
	p := filepath.Join(dir, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

// readLocal returns dir/rel's content, or "" with ok=false when it is absent.
func readLocal(t *testing.T, dir, rel string) (string, bool) {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(dir, filepath.FromSlash(rel)))
	if os.IsNotExist(err) {
		return "", false
	}
	if err != nil {
		t.Fatal(err)
	}
	return string(b), true
}

func mustExistLocal(t *testing.T, dir, rel, want string) {
	t.Helper()
	got, ok := readLocal(t, dir, rel)
	if !ok {
		t.Fatalf("%s missing", rel)
	}
	if got != want {
		t.Fatalf("%s = %q, want %q", rel, got, want)
	}
}

func mustNotExistLocal(t *testing.T, dir, rel string) {
	t.Helper()
	if _, err := os.Lstat(filepath.Join(dir, filepath.FromSlash(rel))); err == nil {
		t.Fatalf("%s exists, want it gone", rel)
	}
}

func wantErr(t *testing.T, err error, substr string) {
	t.Helper()
	if err == nil {
		t.Fatalf("want an error containing %q, got nil", substr)
	}
	if !strings.Contains(err.Error(), substr) {
		t.Fatalf("want an error containing %q, got %v", substr, err)
	}
}

// listEntry is the object shape of ListPaginated / ListPaginatedAll /
// ListPaginatedToFile.
type listEntry struct {
	Name    string `json:"name"`
	IsDir   bool   `json:"isDir"`
	Size    int64  `json:"size"`
	ModTime string `json:"modTime"`
}

func decodeList(t *testing.T, s string) map[string]listEntry {
	t.Helper()
	var entries []listEntry
	if err := json.Unmarshal([]byte(s), &entries); err != nil {
		t.Fatalf("listing is not valid JSON (%v): %s", err, s)
	}
	out := map[string]listEntry{}
	for _, e := range entries {
		out[e.Name] = e
	}
	return out
}

func getTestFs(t *testing.T, remote string) fs.Fs {
	t.Helper()
	f, err := getFs(context.Background(), remote)
	if err != nil {
		t.Fatal(err)
	}
	return f
}
