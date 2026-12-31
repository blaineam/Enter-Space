//go:build !slim
// +build !slim

// Sync files and directories to and from local and remote object stores
// Full build with RC server support (excluded from slim builds)
//
// Nick Craig-Wood <nick@craig-wood.com>
package rclone

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/rclone/rclone/fs"
	// EVERY BACKEND IN THIS FILE COMES FROM HERE, NEVER FROM `fs.NewFs`.
	//
	// `fs.NewFs` builds a complete backend stack every time it is called — for
	// a crypt-over-sftp remote that is a cipher, an SSH connection pool, an
	// HTTP transport and its buffers, several MB — and this file used to call
	// it 36 different places, once per binding call, discarding the result at
	// the end of the operation. Nothing reused them and nothing shut them
	// down, so the Go heap grew by roughly the cost of one backend per call
	// forever: measured on a live macOS session, 861 calls in 73 idle minutes
	// and a 4.5 GB resident footprint on a machine with 300 MB free. The app
	// froze and unfroze as the system paged, which is what "beachballing"
	// and "stuck then it recovers" both were.
	//
	// rclone's own RC server never calls `fs.NewFs` either; it goes through
	// this cache. That is the whole explanation for why the RC transport and
	// the in-process bridge behaved so differently under load all along.
	//
	// `cache.Get` returns the same Fs for the same remote string, expires it
	// on the configured interval, and runs `Shutdown` on eviction so the
	// connections actually close. Same signature, same `fs.ErrorIsFile`
	// contract, so call sites did not change beyond the name.
	"github.com/rclone/rclone/fs/cache"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configfile"
	"github.com/rclone/rclone/fs/fshttp"
	"github.com/rclone/rclone/fs/fspath"
	"github.com/rclone/rclone/fs/hash"
	"github.com/rclone/rclone/fs/log"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/fs/rc"
	"github.com/rclone/rclone/fs/rc/rcserver"
	"github.com/rclone/rclone/lib/http"
	"github.com/rclone/rclone/lib/oauthutil"
	"github.com/rclone/rclone/lib/scryptcache"

	// Selective backend imports — all Tier 1-3 backends per rclone.org/tiers/ (re-check docs/data/backends/*.yaml
	// in the fork whenever rclone is bumped: a backend added upstream is NOT compiled in until it is listed here;
	// Drime, Shade and Huawei Drive were missing from the Add Remote form for exactly that reason).
	// Tier 4 (experimental) and Tier 5 (deprecated) are excluded to reduce binary
	// size. They are also filtered out in Providers.swift excludedProviderTypes.
	//
	// Excluded Tier 4: chunker, compress, filefabric, hasher, iclouddrive, sia
	// Excluded Tier 5: cache, googlephotos, linkbox, protondrive, sharefile
	// RULE (owner, 2026-10-16): EVERY Tier 1-3 backend is compiled in, utility ones included (memory is Tier 1,
	// archive is Tier 3); backends_tier_test.go fails when one is missing. Only Tier 4-5 are left out. What the
	// Add Remote form SHOWS is a separate list: Providers.swift excludedProviderTypes.
	_ "github.com/rclone/rclone/backend/alias"
	_ "github.com/rclone/rclone/backend/archive"
	_ "github.com/rclone/rclone/backend/azureblob"
	_ "github.com/rclone/rclone/backend/azurefiles"
	_ "github.com/rclone/rclone/backend/b2"
	_ "github.com/rclone/rclone/backend/box"
	_ "github.com/rclone/rclone/backend/cloudinary"
	_ "github.com/rclone/rclone/backend/combine"
	_ "github.com/rclone/rclone/backend/crypt"
	_ "github.com/rclone/rclone/backend/doi"
	_ "github.com/rclone/rclone/backend/dosya"
	_ "github.com/rclone/rclone/backend/drime"
	_ "github.com/rclone/rclone/backend/drive"
	_ "github.com/rclone/rclone/backend/dropbox"
	_ "github.com/rclone/rclone/backend/fichier"
	_ "github.com/rclone/rclone/backend/filelu"
	_ "github.com/rclone/rclone/backend/filen"
	_ "github.com/rclone/rclone/backend/filescom"
	_ "github.com/rclone/rclone/backend/ftp"
	_ "github.com/rclone/rclone/backend/gofile"
	_ "github.com/rclone/rclone/backend/googlecloudstorage"
	_ "github.com/rclone/rclone/backend/hdfs"
	_ "github.com/rclone/rclone/backend/hidrive"
	_ "github.com/rclone/rclone/backend/http"
	_ "github.com/rclone/rclone/backend/huaweidrive"
	_ "github.com/rclone/rclone/backend/imagekit"
	_ "github.com/rclone/rclone/backend/internetarchive"
	_ "github.com/rclone/rclone/backend/internxt"
	_ "github.com/rclone/rclone/backend/jottacloud"
	_ "github.com/rclone/rclone/backend/kdrive"
	_ "github.com/rclone/rclone/backend/koofr"
	_ "github.com/rclone/rclone/backend/local"
	_ "github.com/rclone/rclone/backend/mailru"
	_ "github.com/rclone/rclone/backend/mega"
	_ "github.com/rclone/rclone/backend/memory"
	_ "github.com/rclone/rclone/backend/netstorage"
	_ "github.com/rclone/rclone/backend/onedrive"
	_ "github.com/rclone/rclone/backend/opendrive"
	_ "github.com/rclone/rclone/backend/oracleobjectstorage"
	_ "github.com/rclone/rclone/backend/pcloud"
	_ "github.com/rclone/rclone/backend/pikpak"
	_ "github.com/rclone/rclone/backend/pixeldrain"
	_ "github.com/rclone/rclone/backend/premiumizeme"
	_ "github.com/rclone/rclone/backend/putio"
	_ "github.com/rclone/rclone/backend/qingstor"
	_ "github.com/rclone/rclone/backend/quatrix"
	_ "github.com/rclone/rclone/backend/s3"
	_ "github.com/rclone/rclone/backend/seafile"
	_ "github.com/rclone/rclone/backend/sftp"
	_ "github.com/rclone/rclone/backend/shade"
	_ "github.com/rclone/rclone/backend/smb"
	_ "github.com/rclone/rclone/backend/storj"
	_ "github.com/rclone/rclone/backend/sugarsync"
	_ "github.com/rclone/rclone/backend/swift"
	_ "github.com/rclone/rclone/backend/ulozto"
	_ "github.com/rclone/rclone/backend/union"
	_ "github.com/rclone/rclone/backend/webdav"
	_ "github.com/rclone/rclone/backend/yandex"
	_ "github.com/rclone/rclone/backend/zoho"

	// Selective cmd imports — only serve and bisync instead of cmd/all.
	// cmd/all pulled in mount (FUSE), ncdu (terminal UI), tree, and ~25 other
	// CLI commands with heavy deps the app never uses.
	_ "github.com/rclone/rclone/cmd/bisync" // sync/bisync RC endpoint
	_ "github.com/rclone/rclone/cmd/serve"  // serve/start, serve/stop, serve/list RC endpoints

	// Selective serve protocol imports — only protocols the app uses.
	// Excluded: docker (volume plugin, not applicable on mobile).
	// NFS is included for macOS only (the package has //go:build unix
	// constraints, so iOS/tvOS slices still get the no-op stub via
	// nfs_unsupported.go and don't bloat their binaries with the
	// go-nfs dependency tree).
	_ "github.com/rclone/rclone/cmd/serve/dlna"
	_ "github.com/rclone/rclone/cmd/serve/ftp"
	_ "github.com/rclone/rclone/cmd/serve/http"
	_ "github.com/rclone/rclone/cmd/serve/nfs" // serve nfs — macOS automount via helper (5.2.0+)
	_ "github.com/rclone/rclone/cmd/serve/restic"
	_ "github.com/rclone/rclone/cmd/serve/s3"
	_ "github.com/rclone/rclone/cmd/serve/sftp"
	_ "github.com/rclone/rclone/cmd/serve/webdav"

	// Register sync/copy, sync/move, sync/sync RC endpoints — previously
	// pulled in transitively via cmd/all → cmd/sync.
	_ "github.com/rclone/rclone/fs/sync"

	_ "golang.org/x/mobile/bind"
)

var httpserver *rcserver.Server
var httpsserver *rcserver.Server

// How long a FINISHED rc job stays in rclone's registry, and how often the
// reaper sweeps. rclone retains every finished job until it ages past
// JobExpireDuration; nothing else evicts them.
//
// This used to be 24h. The app drives the rc hard — a home-folder file-change
// watch alone sustained ~4 jobs/sec — so at steady state that meant hundreds of
// thousands of live Job structs, each holding its params, output and context.
// A 13.9-hour-old process was found holding 195,817 jobs (195,806 of them
// finished, ids 1 through 195,816: not one had ever been reaped, because none
// had yet reached 24h).
//
// Callers only need a finished job to survive long enough to be polled for its
// final status. The longest poll gap in the app is 10s (ScheduledSyncManager's
// stats loop), so 5 minutes is generous by two orders of magnitude while
// keeping the registry bounded at a few hundred entries. Note this is NOT the
// same knob as the global rc.Opt block that `options/get` reports — these
// literals are what rcserver.Start hands to jobs.SetOpt, and they win.
var (
	jobExpireDuration = fs.Duration(5 * time.Minute)
	jobExpireInterval = fs.Duration(30 * time.Second)
)

// progressReader wraps an io.Reader and writes upload progress to a file
// as bytes are streamed through. Used by WriteFileStream to provide
// real-time progress updates to the Swift progress monitor.
type progressReader struct {
	reader       io.Reader
	totalBytes   int64
	bytesRead    int64
	progressPath string
	fileName     string
	lastUpdate   time.Time
}

func (pr *progressReader) Read(p []byte) (int, error) {
	n, err := pr.reader.Read(p)
	if n > 0 {
		pr.bytesRead += int64(n)
		// Throttle progress file writes to every 250ms
		now := time.Now()
		if now.Sub(pr.lastUpdate) >= 250*time.Millisecond {
			pr.lastUpdate = now
			percentage := 0.0
			if pr.totalBytes > 0 {
				percentage = (float64(pr.bytesRead) / float64(pr.totalBytes)) * 100.0
			}
			if pr.progressPath != "" {
				progressData := fmt.Sprintf("%s|%d|%d|%.1f", pr.fileName, pr.bytesRead, pr.totalBytes, percentage)
				_ = os.WriteFile(pr.progressPath, []byte(progressData), 0644)
			}
		}
	}
	return n, err
}

func (pr *progressReader) Close() error {
	if closer, ok := pr.reader.(io.Closer); ok {
		return closer.Close()
	}
	return nil
}

// Auth URL is now handled directly by oauthutil package in rclone fork
// See lib/oauthutil/oauthutil.go: GetPendingAuthURL(), SetPendingAuthURL(), ClearPendingAuthURL()

// StopRC shuts down both RC listeners. Both are always attempted (an HTTP
// shutdown error used to leave the HTTPS server running), and each is
// forgotten once shut down, so a second StopRC -- StartRC now calls it
// first -- does not shut a server down twice.
func StopRC() error {
	rcServerRunning = false
	var firstErr error
	if httpserver != nil {
		firstErr = httpserver.Shutdown()
		httpserver = nil
	}
	if httpsserver != nil {
		if err := httpsserver.Shutdown(); err != nil && firstErr == nil {
			firstErr = err
		}
		httpsserver = nil
	}
	return firstErr
}

// InitScryptCache initializes the scrypt key cache for the main app (full build).
// This enables caching of derived keys so the FPE can load them without memory-intensive derivation.
// - cacheDir: Directory to store encrypted key cache files (App Group container)
// - encryptionPassword: Password to encrypt cached keys (from iCloud Keychain)
func InitScryptCache(cacheDir string, encryptionPassword string) {
	// Only set values - scryptcache will log only if values change
	scryptcache.SetCacheDir(cacheDir)
	scryptcache.SetEncryptionPassword(encryptionPassword)
	scryptcache.SetSlimBuild(false) // Full build - derive and cache keys
}

// GetScryptCacheDebugState returns the current scrypt cache state as a debug string.
// Call this from Swift to log the state since Go's stdout may not appear in iOS logs.
func GetScryptCacheDebugState() string {
	return scryptcache.GetDebugState()
}

// ValidateAndCleanScryptCache checks all cached keys and removes stale ones.
// Call this at startup to clean up cache files encrypted with old passwords.
// Returns: "valid,stale" counts as a string (gomobile doesn't support multiple return values)
func ValidateAndCleanScryptCache() string {
	valid, stale := scryptcache.ValidateAndCleanCache()
	return fmt.Sprintf("%d,%d", valid, stale)
}

// ReencryptScryptCache re-encrypts all cached scrypt keys when the password rotates.
// This should be called during password roll to preserve cached keys.
// - oldPassword: The old encryption password
// - newPassword: The new encryption password
// Returns error if re-encryption fails.
func ReencryptScryptCache(oldPassword, newPassword string) error {
	_, err := scryptcache.ReencryptAllCaches(oldPassword, newPassword)
	return err
}

// EncryptConfig sets the rclone config encryption password and rewrites
// rclone.conf in encrypted form (the on-disk file gets the
// `RCLONE_ENCRYPT_V0:` framing). Use this when the user enters a password
// in Settings → Config Encryption: before this, RCLONE_CONFIG_PASS only
// _decrypts_ an already-encrypted conf, so the file would still be
// plaintext on disk despite the password being set.
//
// The config must already be loaded (via SetConfigPath + LoadConfig at
// startup) — we just flip the in-memory key and trigger a save. Returns
// an error if the password is empty or the save fails.
func EncryptConfig(password string) error {
	if password == "" {
		return fmt.Errorf("config encryption password cannot be empty")
	}
	if err := config.SetConfigPassword(password); err != nil {
		return err
	}
	// SaveConfig logs but doesn't return errors; LoadedData().Save() does.
	// We call SaveConfig directly to match how the rest of rclone persists
	// changes — it already retries on transient I/O errors.
	config.SaveConfig()
	return nil
}

// DecryptConfig clears the in-memory config encryption key and writes
// rclone.conf back out in plaintext form. Used when the user clears the
// password in Settings → Config Encryption.
func DecryptConfig() error {
	config.RemoveConfigPasswordAndSave()
	return nil
}

// DumpConfigPlaintext serializes the currently-loaded in-memory rclone
// config back to a plaintext INI string. Used by the code editor's
// decrypt-on-open path: the file on disk is encrypted bytes, but the
// already-loaded in-memory config has the same content in plain form
// (rclone decrypted it at startup using RCLONE_CONFIG_PASS), so we just
// re-serialize it instead of re-running scrypt + secretbox in Swift.
//
// Returns an empty string + error if the config isn't loaded yet, or if
// goconfig fails to render the INI (shouldn't happen in practice).
func DumpConfigPlaintext() (string, error) {
	data := config.LoadedData()
	if data == nil {
		return "", fmt.Errorf("config not loaded")
	}
	text, err := data.Serialize()
	if err != nil {
		return "", err
	}
	return text, nil
}

func isFileWritable(filepath string) bool {
	fileInfo, err := os.Stat(filepath)
	if err != nil {
		fmt.Println("Error checking file:", err)
		return false
	}

	mode := fileInfo.Mode()
	isWritable := mode.Perm()&0200 != 0
	return isWritable
}

func applyCustomEnvVars(customEnvVars string) {
	if len(customEnvVars) == 0 {
		return
	}
	var envMap map[string]string
	if err := json.Unmarshal([]byte(customEnvVars), &envMap); err != nil {
		fmt.Printf("[rclone] Failed to parse customEnvVars: %v\n", err)
		return
	}
	for k, v := range envMap {
		os.Setenv(k, v)
		fmt.Printf("[rclone] Custom env var set: %s\n", k)
	}
}

// fpeOnlyEnv is every RCLONE_* variable LoadConfig sets for the File Provider
// path that StartRC does not set itself. Both functions run in the SAME
// process in the main app (LoadConfig is called for direct operations and for
// the conf-encryption pass), and rclone reads its environment ONCE, in
// GlobalOptionsInit. So an RC server (re)started after LoadConfig has run --
// which is every restart after sleep/wake -- inherited CHECKERS=1,
// TRANSFERS=1, NO_CHECK_DEST, NO_TRAVERSE and NO_UPDATE_MODTIME as its
// global defaults. That is the "checkers=1" nobody could find a writer for,
// and NO_UPDATE_MODTIME on a sync means every file re-transfers next run.
// StartRC clears them before applying its own values, so the RC server's
// globals are the ones written below, whatever ran earlier in the process.
// rcServerRunning is true while StartRC's server is up. LoadConfig's
// extension-only tuning and its GlobalOptionsInit must never run under a live
// RC server: they re-initialise the globals that server is using. The main
// app calls LoadConfig for direct operations within a minute of launch, which
// is how "Checkers: 1" came back even after StartRC had cleared the env.
var rcServerRunning bool

var fpeOnlyEnv = []string{
	"RCLONE_TRANSFERS",
	"RCLONE_CHECKERS",
	"RCLONE_NO_CHECK_DEST",
	"RCLONE_NO_TRAVERSE",
	"RCLONE_NO_UPDATE_MODTIME",
	"RCLONE_STREAMING_UPLOAD_CUTOFF",
	"RCLONE_DISABLE_HTTP2",
}

func StartRC(urls string, origins string, user string, pass string, cert string, key string, httpsurls string, base string, tempdir string, chunkcutoff string, logfile string, caller string, htpasswd string, customEnvVars string) error {
	ctx := context.Background()

	if caller != "[File Provider]" {
		// Inside the extension LoadConfig's tuning IS the intended tuning for
		// its RC server too; only the main app must not inherit it.
		for _, k := range fpeOnlyEnv {
			os.Unsetenv(k)
		}
		// The framework starts out collecting often, for the extension's sake.
		debug.SetGCPercent(gcPercent(startGOGC))
	}
	os.Setenv("RCLONE_ICLOUD_MATERIALIZE", "true")
	os.Setenv("RCLONE_USE_MMAP", "true")
	os.Setenv("RCLONE_COPY_LINKS", "true")
	os.Setenv("RCLONE_BUFFER_SIZE", "256K")
	// --list-cutoff is the number of entries in ONE directory listing above
	// which rclone sorts the listing on disk. Reading a spilled listing back
	// re-creates every object with NewObject -- a STAT per file on sftp, a
	// HEAD per object on S3 -- so at the previous value of 50 nearly every
	// directory paid one extra round trip per entry, and a NAS that refuses
	// STAT turned each into "sorter: failed to re-create object". 100k
	// entries in one directory is ~50 MB in memory and the point at which
	// spilling is worth a round trip per entry. rclone's own default is 1M.
	os.Setenv("RCLONE_LIST_CUTOFF", "100000")
	os.Setenv("RCLONE_MULTI_THREAD_STREAMS", "0")
	os.Setenv("RCLONE_MAX_BUFFER_MEMORY", "0") // Disable pool memory semaphore to prevent deadlocks on large files
	os.Setenv("RCLONE_B2_UPLOAD_CUTOFF", "5G") // Force single PUT, avoid multipart chunk buffering
	os.Setenv("RCLONE_S3_UPLOAD_CUTOFF", "5G") // Same for S3-compatible backends
	os.Setenv("RCLONE_MODIFY_WINDOW", "1s")    // Backends like pCloud store modtimes at 1s precision; without this, sub-second diffs cause mass re-transfers

	if len(caller) > 0 {
		fmt.Printf("Caller: %s\n", caller)
	}

	if len(tempdir) > 0 {
		if isFileWritable(tempdir) {
			fmt.Printf("File %s is writable\n", tempdir)
			os.Setenv("TMPDIR", tempdir)
			os.Setenv("HOME", tempdir)
		} else {
			fmt.Printf("File %s is not writable\n", tempdir)
		}
	}

	if len(chunkcutoff) > 0 {
		os.Setenv("RCLONE_STREAMING_UPLOAD_CUTOFF", chunkcutoff)
	}

	if len(logfile) > 0 {
		if isFileWritable(logfile) {
			fmt.Printf("File %s is writable\n", logfile)
			os.Setenv("RCLONE_LOG_FILE", logfile)
			os.Setenv("RCLONE_LOG_LEVEL", "INFO")
			log.Opt.File = logfile
			log.InitLogging()
		} else {
			fmt.Printf("File %s is not writable\n", logfile)
		}
	}
	// Apply user-defined environment variables last so they can override defaults
	applyCustomEnvVars(customEnvVars)
	// Cap Go's goroutine scheduler to 2 OS threads. This is a GUI backup app,
	// not a dedicated CLI tool — there's no reason to peg every core.
	// Allow override via env var for power users.
	maxProcs := 2
	if gmp := os.Getenv("GOMAXPROCS"); gmp != "" {
		if n, err := strconv.Atoi(gmp); err == nil && n > 0 {
			maxProcs = n
		}
	}
	prev := runtime.GOMAXPROCS(maxProcs)
	fmt.Printf("[rclone] GOMAXPROCS set to %d (was %d)\n", maxProcs, prev)
	// Safety: force MAX_BUFFER_MEMORY=0 after custom env vars to prevent pool semaphore deadlocks.
	// Any value > 0 but smaller than the buffer page size causes permanent stalls on large files.
	// Memory is already constrained by Transfers, chunk_size, upload_concurrency, and iOS process limits.
	os.Setenv("RCLONE_MAX_BUFFER_MEMORY", "0")
	// Populate global config structs (fs.Config, etc.) from env vars.
	// librclone.Initialize() skips GlobalOptionsInit(), so we call it here
	// after all os.Setenv calls are done so options/get reflects the correct values.
	if err := fs.GlobalOptionsInit(); err != nil {
		fmt.Printf("[rclone] Warning: GlobalOptionsInit failed: %v\n", err)
	}
	shouldAuth := ((len(user) >= 3 && len(pass) >= 3) || len(htpasswd) >= 3)
	auth := http.AuthConfig{
		BasicUser: user,
		BasicPass: pass,
		HtPasswd:  htpasswd,
	}
	var err error = nil
	// No plain-HTTP address means no plain-HTTP listener. The app runs the RC
	// server HTTPS-only and passes urls == "", which strings.Split turns into
	// [""] -- and rclone reads an empty address as "every interface, any
	// port". So every StartRC opened a cleartext RC listener on *:<random>,
	// reachable from the LAN (basic auth over plain HTTP), and every restart
	// leaked another one: the httpserver global was overwritten without the
	// old server being shut down. A production app up for a day had dozens.
	//
	// So StartRC replaces whatever it started before rather than orphaning
	// it: a retry after a failed start would otherwise also find its own
	// leaked HTTPS listener holding the port it is retrying on.
	_ = StopRC()
	httpserver, httpsserver = nil, nil
	if strings.TrimSpace(urls) != "" {
		httpOptions := rc.Opt.HTTP
		httpOptions.ListenAddr = strings.Split(urls, ",")
		httpOptions.AllowOrigin = origins
		httpOptions.BaseURL = base
		httpserver, err = rcserver.Start(ctx, &rc.Options{
			HTTP:              httpOptions,
			Enabled:           true,
			Serve:             true,
			Files:             "",
			NoAuth:            !shouldAuth,
			IsolatePages:      true,
			Auth:              auth,
			WebUI:             false,
			WebGUIUpdate:      false,
			WebGUIFetchURL:    "",
			JobExpireDuration: jobExpireDuration,
			JobExpireInterval: jobExpireInterval,
		})
	}
	// Keep the HTTP listener's error: the HTTPS start below reassigns err, and
	// used to overwrite a failed HTTP start (port in use) with its own nil, so
	// StartRC reported success for an RC server that was never listening.
	httpErr := err
	if len(httpsurls) > 0 && len(cert) > 0 && len(key) > 0 {
		httpsOptions := rc.Opt.HTTP
		httpsOptions.ListenAddr = strings.Split(httpsurls, ",")
		httpsOptions.AllowOrigin = origins
		httpsOptions.BaseURL = base
		httpsOptions.TLSCert = cert
		httpsOptions.TLSKey = key
		httpsserver, err = rcserver.Start(context.Background(), &rc.Options{
			HTTP:              httpsOptions,
			Enabled:           true,
			Serve:             true,
			Files:             "",
			NoAuth:            !shouldAuth,
			IsolatePages:      true,
			Auth:              auth,
			WebUI:             false,
			WebGUIUpdate:      false,
			WebGUIFetchURL:    "",
			JobExpireDuration: jobExpireDuration,
			JobExpireInterval: jobExpireInterval,
		})
	}
	// Running means a listener is up and none failed; HTTPS-only counts.
	rcServerRunning = httpErr == nil && err == nil && (httpserver != nil || httpsserver != nil)
	if httpErr != nil {
		return httpErr
	}
	if err != nil {
		return err
	}
	return nil
}

// TuneMemory caps the Go heap and makes the collector far more eager.
//
// The iOS File Provider extension is killed at a hard 21 MB
// (JetsamEvent: per-process-limit), and a folder download runs many transfers
// at once. A soft memory limit makes the runtime collect as it approaches the
// cap instead of growing into the kill.
//
// NB: the old `os.Setenv("GOGC", …)` in ListPaginatedToFile does nothing — the
// runtime reads GOGC once at startup. These calls take effect immediately.
func TuneMemory(limitMB int, gcPercent int) {
	if limitMB > 0 {
		debug.SetMemoryLimit(int64(limitMB) << 20)
	}
	if gcPercent > 0 {
		debug.SetGCPercent(gcPercent)
	}
	fmt.Printf("[FPE-Go] memory limit %d MB, GC percent %d\n", limitMB, gcPercent)
}

// startGOGC is GOGC as the process started, before anything here set it.
var startGOGC = os.Getenv("GOGC")

// gcPercent is the collector setting GOGC asks for: Go's own default unless it
// says otherwise.
func gcPercent(gogc string) int {
	if gogc == "off" {
		return -1
	}
	if percent, err := strconv.Atoi(gogc); err == nil {
		return percent
	}
	return 100
}

// ReleaseMemory collects the Go heap and returns what is free to the system.
// For the iOS File Provider, which lives within about 20 MB and is left with
// the garbage of starting up.
func ReleaseMemory() {
	debug.FreeOSMemory()
}

// configMu makes a config (re)load atomic to everything that opens a remote.
//
// configfile.Install() swaps in a fresh, EMPTY store and Load() refills it, and
// the Fs cache is cleared right after. A remote opened in between found no
// section for itself: on iOS a folder download reaching a just-launched File
// Provider extension failed dozens of reads at once with
//
//	failed to create source filesystem: didn't find section in config file ("S3")
//
// Reloads hold the write side; every cache.Get goes through getFs (read side).
var configMu sync.RWMutex

// getFs opens (or reuses) a remote, never during a config reload.
func getFs(ctx context.Context, remote string) (fs.Fs, error) {
	configMu.RLock()
	defer configMu.RUnlock()
	return cache.Get(ctx, remote)
}

func SetConfigPath(configPath string) error {
	configMu.Lock()
	clearRangeObjectCache()
	defer configMu.Unlock()
	err := config.SetConfigPath(configPath)
	configfile.Install()
	if err != nil {
		return err
	}
	return nil
}

// StartAuthURLCapture clears any pending auth URL before starting OAuth flow
// Call this before initiating OAuth flow
func StartAuthURLCapture() {
	oauthutil.ClearPendingAuthURL()
	fmt.Println("[AUTH] Cleared pending auth URL, ready for OAuth flow")
}

// StopAuthURLCapture is a no-op - auth URL is automatically cleared after OAuth completes
// Kept for API compatibility with Swift side
func StopAuthURLCapture() {
	fmt.Println("[AUTH] OAuth flow cleanup")
}

// GetAuthState returns the pending OAuth auth URL from the rclone oauthutil package
// Returns empty string if no OAuth flow is in progress
func GetAuthState() string {
	return oauthutil.GetPendingAuthURL()
}

// ClearAuthState clears the pending auth URL
func ClearAuthState() {
	oauthutil.ClearPendingAuthURL()
}

// CancelPendingAuth cancels any in-progress OAuth flow
// Call this when the user dismisses the OAuth browser/webview without completing auth
// Returns true if an auth flow was cancelled, false if none was in progress
func CancelPendingAuth() bool {
	fmt.Println("[AUTH] CancelPendingAuth called")
	result := oauthutil.CancelPendingAuth()
	if result {
		fmt.Println("[AUTH] Successfully cancelled pending OAuth flow")
	} else {
		fmt.Println("[AUTH] No pending OAuth flow to cancel")
	}
	return result
}

// MARK: - Native File Operations (bypassing RC server for File Provider Extension)

// LoadConfig loads the rclone configuration without starting the RC server
// This is used by the File Provider Extension to access remotes without the webserver overhead
func LoadConfig(configPath string, tempDir string, customEnvVars string) error {
	if rcServerRunning {
		// This process already runs the RC server (the main app calling in for
		// a direct operation). Its globals belong to that server; the tuning
		// below is for a process that is ONLY the extension. The caller's own
		// env (RCLONE_CONFIG_PASS and friends) and the config file still apply.
		applyCustomEnvVars(customEnvVars)
		return loadConfigFile(configPath)
	}
	// Set environment variables for optimal FPE performance with aggressive streaming
	os.Setenv("RCLONE_ICLOUD_MATERIALIZE", "true")
	os.Setenv("RCLONE_USE_MMAP", "false") // Disable mmap for FPE
	os.Setenv("RCLONE_COPY_LINKS", "true")
	os.Setenv("RCLONE_BUFFER_SIZE", "16k")        // Very small buffer for FPE (16KB)
	os.Setenv("RCLONE_LIST_CUTOFF", "20000")      // See StartRC: spilling costs a STAT/HEAD per entry on read-back; 20k entries is ~10 MB
	os.Setenv("RCLONE_MULTI_THREAD_STREAMS", "0") // Disable multi-threading entirely
	os.Setenv("RCLONE_MAX_BUFFER_MEMORY", "0")    // Disable pool memory semaphore (pool page=1MB, any limit below that deadlocks)
	os.Setenv("RCLONE_S3_UPLOAD_CUTOFF", "5G")    // Force single PUT, never multipart (keeps memory low)
	os.Setenv("RCLONE_B2_UPLOAD_CUTOFF", "5G")    // Same for B2 native backend

	// Force streaming mode for uploads to prevent OOM on large files
	os.Setenv("RCLONE_STREAMING_UPLOAD_CUTOFF", "0") // Always use streaming
	os.Setenv("RCLONE_TRANSFERS", "1")               // Single transfer at a time
	os.Setenv("RCLONE_CHECKERS", "1")                // Single checker
	os.Setenv("RCLONE_NO_CHECK_DEST", "true")        // Skip destination checks to save memory

	// Disable multipart uploads to prevent buffering
	os.Setenv("RCLONE_DISABLE_HTTP2", "true")     // Force HTTP/1.1 for simpler streaming
	os.Setenv("RCLONE_NO_TRAVERSE", "true")       // Don't traverse directories
	os.Setenv("RCLONE_NO_UPDATE_MODTIME", "true") // Skip modtime updates to save memory

	if len(tempDir) > 0 && isFileWritable(tempDir) {
		os.Setenv("TMPDIR", tempDir)
		os.Setenv("HOME", tempDir)
	}

	// Apply user-defined environment variables last so they can override defaults
	applyCustomEnvVars(customEnvVars)
	// Populate global config structs from env vars (same reason as in StartRC).
	if err := fs.GlobalOptionsInit(); err != nil {
		fmt.Printf("[FPE-Go] Warning: GlobalOptionsInit failed: %v\n", err)
	}
	return loadConfigFile(configPath)
}

// loadConfigFile points rclone at configPath and (re)loads it -- the part of
// LoadConfig that is safe under a running RC server.
func loadConfigFile(configPath string) error {
	configMu.Lock()
	clearRangeObjectCache()
	defer configMu.Unlock()
	err := config.SetConfigPath(configPath)
	if err != nil {
		return err
	}

	configfile.Install()

	// Load the config file
	err = config.Data().Load()
	if err != nil {
		return err
	}

	// THE Fs CACHE IS KEYED BY REMOTE STRING, NOT BY CONFIG CONTENTS.
	//
	// Every backend below is now obtained through `cache.Get`, which returns
	// the SAME live Fs for the same remote string until it expires. That is
	// the point — see the note on the cache import — but it means a remote
	// whose credentials, endpoint or password just changed on disk would keep
	// being served by the backend built from the OLD settings.
	//
	// Config has just been (re)loaded, so drop them. The finalizer shuts each
	// one down properly on the way out, closing its connections.
	cache.Clear()

	// Log remote count (not names) for debugging
	remotes := config.Data().GetSectionList()
	fmt.Printf("[FPE-Go] ✅ Config loaded successfully. Available remotes: %d\n", len(remotes))

	return nil
}

// jsonEscape returns s escaped for use between the double quotes of a JSON
// string literal (quotes, backslashes and control characters).
//
// The listings below build their JSON with Sprintf. ListPaginated and
// ListPaginatedAll used to insert names raw, and ListPaginatedToFile and
// GetFileInfo escaped only `"`, so one file called `say "hi".txt` (or, on
// the others, `back\slash.txt`) made the whole listing unparseable for the
// Swift side — the folder came back empty or failed to open. HTML escaping
// is off so ordinary names (`Q&A <draft>.txt`) are emitted byte-for-byte as
// before.
func jsonEscape(s string) string {
	var b strings.Builder
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(s) // a string always encodes
	out := b.String() // "\"...\"\n"
	return out[1 : len(out)-2]
}

// ListPaginated performs a paginated directory listing
// Returns JSON array of file objects with pagination info
// maxItems: maximum items to return (for memory efficiency)
// Returns: JSON string with files array
func ListPaginated(remotePath string, maxItems int) (string, error) {
	ctx := context.Background()

	// Parse remote:path format manually (fspath.Split incorrectly handles paths with slashes)
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return "", fmt.Errorf("invalid remote path format: %s", remotePath)
	}
	remoteName := remotePath[:colonIdx+1] // e.g., "B2:"
	dirPath := remotePath[colonIdx+1:]    // e.g., "lestone/Documents"

	// Create filesystem for the remote root
	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return "", fmt.Errorf("failed to create filesystem: %w", err)
	}

	// Use ListP for efficient paginated listing with limits
	// This checks if backend supports ListP feature and falls back to List
	entries := make([]fs.DirEntry, 0, maxItems)
	count := 0

	listP := func(ctx context.Context, f fs.Fs, dir string, callback fs.ListRCallback) error {
		if doListP := f.Features().ListP; doListP != nil {
			// Backend supports native pagination
			return doListP(ctx, dir, callback)
		}
		// Fallback to regular List
		dirEntries, err := f.List(ctx, dir)
		if err != nil {
			return err
		}
		return callback(dirEntries)
	}

	listErr := listP(ctx, fsInfo, dirPath, func(batch fs.DirEntries) error {
		for _, entry := range batch {
			if count >= maxItems {
				return fs.ErrorListAborted
			}
			entries = append(entries, entry)
			count++
		}
		return nil
	})

	// ErrorListAborted is expected when we hit maxItems
	if listErr != nil && listErr != fs.ErrorListAborted {
		return "", fmt.Errorf("failed to list: %w", listErr)
	}

	// Convert to JSON (simplified structure for memory efficiency)
	result := "["
	for i, entry := range entries {
		if i > 0 {
			result += ","
		}

		// entry.Remote() returns full path relative to fs root (e.g., "folder/file.txt")
		// We need just the filename for display, use path.Base()
		remotePath := entry.Remote()
		name := path.Base(remotePath)
		isDir := false
		size := int64(0)
		modTime := ""

		if obj, ok := entry.(fs.Object); ok {
			size = obj.Size()
			modTime = obj.ModTime(ctx).Format(time.RFC3339)
		} else if dir, ok := entry.(fs.Directory); ok {
			isDir = true
			// Get directory modTime - critical for proper sync state
			dirModTime := dir.ModTime(ctx)
			if !dirModTime.IsZero() {
				modTime = dirModTime.Format(time.RFC3339)
			} else {
				// Use current time as fallback to ensure non-empty version
				modTime = time.Now().UTC().Format(time.RFC3339)
			}
		}

		result += fmt.Sprintf(`{"name":"%s","isDir":%t,"size":%d,"modTime":"%s"}`,
			jsonEscape(name), isDir, size, modTime)
	}
	result += "]"

	return result, nil
}

// ListPaginatedAll performs a full directory listing, retrieving ALL items
// Returns all entries as JSON array in memory
// WARNING: Can use significant memory for large directories. Use ListPaginatedToFile instead.
func ListPaginatedAll(remotePath string, batchSize int) (string, error) {
	ctx := context.Background()

	// ListPaginatedAll

	// Split remote and directory path first
	remoteName, dirPath := splitFsRootAndPath(remotePath)
	// Split: remoteName, dirPath

	// Create filesystem for the remote root
	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create filesystem for %s: %v\n", remoteName, err)
		return "", fmt.Errorf("failed to create filesystem: %w", err)
	}

	// Use strings.Builder for string concatenation
	var builder strings.Builder
	builder.WriteString("[")

	totalCount := 0
	firstItem := true

	listP := func(ctx context.Context, f fs.Fs, dir string, callback fs.ListRCallback) error {
		if doListP := f.Features().ListP; doListP != nil {
			return doListP(ctx, dir, callback)
		}
		dirEntries, err := f.List(ctx, dir)
		if err != nil {
			return err
		}
		return callback(dirEntries)
	}

	listErr := listP(ctx, fsInfo, dirPath, func(batch fs.DirEntries) error {
		for _, entry := range batch {
			if !firstItem {
				builder.WriteString(",")
			}
			firstItem = false

			name := path.Base(entry.Remote())
			isDir := false
			size := int64(0)
			modTime := ""

			if obj, ok := entry.(fs.Object); ok {
				size = obj.Size()
				modTime = obj.ModTime(ctx).Format(time.RFC3339)
			} else if dir, ok := entry.(fs.Directory); ok {
				isDir = true
				// Get directory modTime - critical for proper sync state
				dirModTime := dir.ModTime(ctx)
				if !dirModTime.IsZero() {
					modTime = dirModTime.Format(time.RFC3339)
				} else {
					// Use current time as fallback to ensure non-empty version
					modTime = time.Now().UTC().Format(time.RFC3339)
				}
			}

			fmt.Fprintf(&builder, `{"name":"%s","isDir":%t,"size":%d,"modTime":"%s"}`,
				jsonEscape(name), isDir, size, modTime)

			totalCount++
		}

		batch = nil
		if totalCount%1000 == 0 {
			runtime.GC()
		}
		return nil
	})

	if listErr != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to list: %v\n", listErr)
		return "", fmt.Errorf("failed to list: %w", listErr)
	}

	builder.WriteString("]")
	return builder.String(), nil
}

// ListPaginatedToFile performs a full directory listing, streaming results to a temp file
// This ensures minimal memory usage regardless of directory size
// Each batch is written to disk immediately and then discarded from memory
// Returns: filepath to the temporary JSONL file (one JSON object per line)
func ListPaginatedToFile(remotePath string) (string, error) {
	ctx := context.Background()

	// Set GOGC to 5 (default is 100) for ULTRA aggressive GC
	// This triggers GC when heap grows by only 5%
	// Absolute maximum CPU cost for minimum memory footprint
	os.Setenv("GOGC", "5")

	// ListPaginatedToFile

	// Split remote and directory path first
	remoteName, dirPath := splitFsRootAndPath(remotePath)
	// Split: remoteName, dirPath

	// Create filesystem for the remote root
	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create filesystem for %s: %v\n", remoteName, err)
		return "", fmt.Errorf("failed to create filesystem: %w", err)
	}

	// Create temp file in App Group container for the FPE to read
	homeDir := os.Getenv("HOME")
	if homeDir == "" {
		return "", fmt.Errorf("HOME environment variable not set")
	}

	// Use a unique filename based on path to avoid conflicts
	sanitizedPath := strings.ReplaceAll(remotePath, ":", "_")
	sanitizedPath = strings.ReplaceAll(sanitizedPath, "/", "_")
	tempFilePath := fmt.Sprintf("%s/.list_cache_%s.jsonl", homeDir, sanitizedPath)

	// Remove any existing file first
	os.Remove(tempFilePath)

	// Create the temp file with minimal buffering for memory efficiency
	tempFile, err := os.OpenFile(tempFilePath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0644)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create temp file: %v\n", err)
		return "", fmt.Errorf("failed to create temp file: %w", err)
	}
	defer tempFile.Close()

	fmt.Printf("[FPE-Go] 📝 Writing list results to temp file: %s\n", tempFilePath)

	totalCount := 0

	listP := func(ctx context.Context, f fs.Fs, dir string, callback fs.ListRCallback) error {
		if doListP := f.Features().ListP; doListP != nil {
			// Backend supports native pagination
			fmt.Printf("[FPE-Go] Using native ListP for better performance\n")
			return doListP(ctx, dir, callback)
		}
		// Fallback to regular List
		fmt.Printf("[FPE-Go] ListP not supported, using regular List\n")
		dirEntries, err := f.List(ctx, dir)
		if err != nil {
			return err
		}
		return callback(dirEntries)
	}

	listErr := listP(ctx, fsInfo, dirPath, func(batch fs.DirEntries) error {
		// Write each entry in the batch to the file immediately
		// Use JSONL format (one JSON object per line) for easy streaming reads
		for _, entry := range batch {
			name := path.Base(entry.Remote())
			isDir := false
			size := int64(0)
			modTime := ""

			if obj, ok := entry.(fs.Object); ok {
				size = obj.Size()
				modTime = obj.ModTime(ctx).Format(time.RFC3339)
			} else if dir, ok := entry.(fs.Directory); ok {
				isDir = true
				// Get directory modTime - critical for proper sync state
				dirModTime := dir.ModTime(ctx)
				if !dirModTime.IsZero() {
					modTime = dirModTime.Format(time.RFC3339)
				} else {
					// Use current time as fallback to ensure non-empty version
					modTime = time.Now().UTC().Format(time.RFC3339)
				}
			}

			// Write JSON line to file (name escaped for JSON — see jsonEscape)
			escapedName := jsonEscape(name)
			jsonLine := fmt.Sprintf(`{"name":"%s","isDir":%t,"size":%d,"modTime":"%s"}`+"\n",
				escapedName, isDir, size, modTime)

			_, err := tempFile.WriteString(jsonLine)
			if err != nil {
				fmt.Printf("[FPE-Go] ❌ Failed to write to temp file: %v\n", err)
				return fmt.Errorf("failed to write to temp file: %w", err)
			}

			totalCount++
		}

		// Log progress (only every 500 items to reduce memory from logging)
		if totalCount%500 == 0 {
			// wrote items
		}

		// Explicitly clear each entry to help GC release memory immediately
		for i := range batch {
			batch[i] = nil
		}
		batch = nil

		// Force GC after EVERY batch for minimal memory footprint
		runtime.GC()

		// Flush file buffer immediately to release memory
		tempFile.Sync()

		if totalCount%1000 == 0 {
			// GC
		}

		return nil
	})

	if listErr != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to list: %v\n", listErr)
		os.Remove(tempFilePath) // Clean up temp file on error
		return "", fmt.Errorf("failed to list: %w", listErr)
	}

	// Sync to ensure all data is written to disk
	tempFile.Sync()

	fmt.Printf("[FPE-Go] ✅ Wrote %d items to temp file: %s\n", totalCount, tempFilePath)

	return tempFilePath, nil
}

// progressWriter wraps an io.Writer to track bytes written without accumulating stats
type progressWriter struct {
	writer       io.Writer
	totalBytes   int64
	writtenBytes int64
	lastUpdate   time.Time
	fileName     string
	progressPath string // Unique progress file for this download
}

func (pw *progressWriter) Write(p []byte) (int, error) {
	n, err := pw.writer.Write(p)
	pw.writtenBytes += int64(n)

	// Update progress every 500ms to avoid too many file writes
	if time.Since(pw.lastUpdate) > 500*time.Millisecond {
		// Write progress to unique file for this download
		writeDownloadProgress(pw.progressPath, pw.fileName, pw.writtenBytes, pw.totalBytes)
		pw.lastUpdate = time.Now()
	}

	return n, err
}

// writeDownloadProgress writes download progress to a unique file per download
func writeDownloadProgress(progressPath string, fileName string, current int64, total int64) {
	percentage := float64(current) / float64(total) * 100
	progressData := fmt.Sprintf("%s|%d|%d|%.1f", fileName, current, total, percentage)

	os.WriteFile(progressPath, []byte(progressData), 0644)
}

// finishDownload closes both ends of a download, which has only worked if both
// say so: a remote may check what it sent only when it is closed, and a disk
// may report a failed write only then.
func finishDownload(source, destination io.Closer) error {
	return errors.Join(source.Close(), destination.Close())
}

// ReadFileStream reads a file from a remote in streaming fashion with progress tracking
// remotePath: full path like "remote:path/to/file"
// destPath: local destination path
// progressPath: path where progress file should be written (passed from Swift)
// Returns: error if any
func ReadFileStream(remotePath string, destPath string, progressPath string) error {
	ctx := context.Background()

	fmt.Printf("[FPE-Go] ReadFileStream called with remotePath=%s, destPath=%s, progressPath=%s\n", remotePath, destPath, progressPath)

	// Split remote and file path
	remoteName, objPath := splitFsRootAndPath(remotePath)
	fmt.Printf("[FPE-Go] Split result: remoteName=%s, objPath=%s\n", remoteName, objPath)

	// Get the source filesystem
	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create source filesystem: %v\n", err)
		return fmt.Errorf("failed to create source filesystem: %w", err)
	}

	// Get the object
	obj, err := fsInfo.NewObject(ctx, objPath)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to get object: %v\n", err)
		return fmt.Errorf("failed to get object: %w", err)
	}

	fileSize := obj.Size()
	fileName := objPath
	fmt.Printf("[FPE-Go] Object size: %d bytes\n", fileSize)

	// Open the object for reading
	reader, err := obj.Open(ctx)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to open object: %v\n", err)
		return fmt.Errorf("failed to open object: %w", err)
	}
	finished := false
	defer func() {
		if !finished {
			_ = reader.Close() // already failing
		}
	}()

	// Create destination file
	destFile, err := os.Create(destPath)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create destination file: %v\n", err)
		return fmt.Errorf("failed to create destination file: %w", err)
	}
	defer func() {
		if !finished {
			_ = destFile.Close() // already failing
		}
	}()

	// Wrap destination file with progress writer - no memory accumulation
	// Initialize lastUpdate to 1 second in the past so first Write() triggers progress update
	progressWr := &progressWriter{
		writer:       destFile,
		totalBytes:   fileSize,
		writtenBytes: 0,
		lastUpdate:   time.Now().Add(-1 * time.Second),
		fileName:     fileName,
		progressPath: progressPath,
	}

	// Clear any existing progress
	writeDownloadProgress(progressPath, fileName, 0, fileSize)

	// Stream copy with minimal buffer (16KB matches RCLONE_BUFFER_SIZE env var)
	buffer := make([]byte, 16*1024)
	bytesWritten, err := io.CopyBuffer(progressWr, reader, buffer)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to copy data: %v\n", err)
		// Clean up progress file on error
		os.Remove(progressPath)
		return fmt.Errorf("failed to copy data: %w", err)
	}

	finished = true
	if err := finishDownload(reader, destFile); err != nil {
		fmt.Printf("[FPE-Go] ❌ Download did not finish cleanly: %v\n", err)
		os.Remove(progressPath)
		os.Remove(destPath)
		return fmt.Errorf("failed to finish download: %w", err)
	}

	// Write 100% completion
	writeDownloadProgress(progressPath, fileName, fileSize, fileSize)

	fmt.Printf("[FPE-Go] ✅ Downloaded successfully: %d bytes written to %s\n", bytesWritten, destPath)
	return nil
}

// MaxReadRangeBytes caps a single ReadRange call. gomobile hands the result
// to Swift as one NSData, so a runaway length would be a runaway allocation;
// callers (AVAssetResourceLoader) ask in bounded chunks anyway.
const MaxReadRangeBytes = 8 * 1024 * 1024

// ReadRangeTimeout bounds one ReadRange call end to end.
const ReadRangeTimeout = readRangeFirstAttempt + readRangeRetryAttempt

// ReadRange returns up to `length` bytes of a remote file starting at
// `offset`, using a ranged open (fs.RangeOption) so only that window crosses
// the network. It is the in-process replacement for HTTP Range requests
// against the RC server, which does not survive iOS backgrounding.
//
// A request that starts at or past EOF returns zero bytes and no error; one
// that straddles EOF returns the bytes up to EOF. The reader is always closed
// before returning, so a cancelled caller leaks nothing.
//
// Robustness against a phone that slept: pooled keep-alive connections die silently while the
// device is locked, and the next request on one hangs until its deadline (observed as a stream
// of "context deadline exceeded" on PROPFIND and GET at the same second after unlocking). So the
// first attempt is short; if it times out or the connection looks dead, idle connections are
// dropped and it is retried once on a fresh one.
func ReadRange(remotePath string, offset int64, length int64) ([]byte, error) {
	if offset < 0 {
		return nil, fmt.Errorf("invalid offset %d", offset)
	}
	if length <= 0 {
		return []byte{}, nil
	}
	if length > MaxReadRangeBytes {
		length = MaxReadRangeBytes
	}
	data, err := readRangeAttempt(remotePath, offset, length, readRangeFirstAttempt)
	if err != nil && isDeadConnectionError(err) {
		dropCachedRangeObject(remotePath)
		closeIdleHTTPConnections()
		data, err = readRangeAttempt(remotePath, offset, length, readRangeRetryAttempt)
	}
	return data, err
}

// ReadRangeOnce is ReadRange without its internal retry: one bounded attempt. The Swift caller owns
// the retry policy (several attempts, growing delays, a slot released while it waits), so a failure
// here must return promptly instead of consuming the whole budget.
func ReadRangeOnce(remotePath string, offset int64, length int64) ([]byte, error) {
	if offset < 0 {
		return nil, fmt.Errorf("invalid offset %d", offset)
	}
	if length <= 0 {
		return []byte{}, nil
	}
	if length > MaxReadRangeBytes {
		length = MaxReadRangeBytes
	}
	data, err := readRangeAttempt(remotePath, offset, length, readRangeOnceTimeout)
	if err != nil {
		dropCachedRangeObject(remotePath)
	}
	return data, err
}

// RangeFileSize returns the size of a remote file with the same bounded, cached lookup the range
// reads use, or -1 when the file does not exist. (GetFileInfo had no timeout: a dead connection
// held the caller for rclone's default five minutes.)
func RangeFileSize(remotePath string) (int64, error) {
	if obj, ok := cachedRangeObjectFor(remotePath); ok {
		return obj.Size(), nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), readRangeOnceTimeout)
	defer cancel()
	remoteName, objPath := splitFsRootAndPath(remotePath)
	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return -1, fmt.Errorf("failed to create filesystem: %w", err)
	}
	obj, err := fsInfo.NewObject(ctx, objPath)
	if err != nil {
		if errors.Is(err, fs.ErrorObjectNotFound) || errors.Is(err, fs.ErrorIsDir) || errors.Is(err, fs.ErrorDirNotFound) {
			return -1, nil
		}
		return -1, fmt.Errorf("failed to get object: %w", err)
	}
	storeRangeObject(remotePath, obj)
	return obj.Size(), nil
}

const (
	readRangeFirstAttempt = 12 * time.Second
	readRangeRetryAttempt = 20 * time.Second
	// One attempt of ReadRangeOnce / RangeFileSize; the caller retries.
	readRangeOnceTimeout = 15 * time.Second
)

// ResetNetworkConnections drops idle pooled HTTP connections. The app calls it when it returns
// to the foreground or the network path changes: anything idle across a sleep is likely dead.
func ResetNetworkConnections() {
	closeIdleHTTPConnections()
}

func closeIdleHTTPConnections() {
	fshttp.NewTransport(context.Background()).CloseIdleConnections()
}

// isDeadConnectionError reports failures that mean "this connection is not going to answer"
// rather than "the file is not there".
func isDeadConnectionError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	msg := strings.ToLower(err.Error())
	for _, needle := range []string{"deadline exceeded", "i/o timeout", "connection reset", "broken pipe",
		"use of closed network connection", "connection refused", "no such host", "eof", "tls: "} {
		if strings.Contains(msg, needle) {
			return true
		}
	}
	return false
}

// rangeObjectCache holds the fs.Object for a path for a few minutes. Every chunk of a streamed file
// used to start with a metadata round trip (a PROPFIND on WebDAV) — one per 256 KB–2 MB — which
// doubled the requests against slow servers and was the first thing to time out.
var rangeObjectCache sync.Map // remotePath -> cachedRangeObject

type cachedRangeObject struct {
	obj fs.Object
	at  time.Time
}

const (
	rangeObjectTTL     = 5 * time.Minute
	rangeObjectMaxSize = 256
)

func cachedRangeObjectFor(remotePath string) (fs.Object, bool) {
	if v, ok := rangeObjectCache.Load(remotePath); ok {
		c := v.(cachedRangeObject)
		if time.Since(c.at) < rangeObjectTTL {
			return c.obj, true
		}
		rangeObjectCache.Delete(remotePath)
	}
	return nil, false
}

func storeRangeObject(remotePath string, obj fs.Object) {
	n := 0
	rangeObjectCache.Range(func(_, _ any) bool { n++; return true })
	if n >= rangeObjectMaxSize {
		rangeObjectCache.Range(func(k, _ any) bool { rangeObjectCache.Delete(k); return true })
	}
	rangeObjectCache.Store(remotePath, cachedRangeObject{obj: obj, at: time.Now()})
}

// clearRangeObjectCache forgets every cached object; called whenever the config is reloaded,
// since a changed remote must not be served from a stale fs.Object.
func clearRangeObjectCache() {
	rangeObjectCache.Range(func(k, _ any) bool { rangeObjectCache.Delete(k); return true })
}

func dropCachedRangeObject(remotePath string) {
	rangeObjectCache.Delete(remotePath)
}

func readRangeAttempt(remotePath string, offset int64, length int64, timeout time.Duration) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	obj, cached := cachedRangeObjectFor(remotePath)
	if !cached {
		remoteName, objPath := splitFsRootAndPath(remotePath)
		fsInfo, err := getFs(ctx, remoteName)
		if err != nil {
			return nil, fmt.Errorf("failed to create filesystem: %w", err)
		}
		obj, err = fsInfo.NewObject(ctx, objPath)
		if err != nil {
			return nil, fmt.Errorf("failed to get object: %w", err)
		}
		storeRangeObject(remotePath, obj)
	}
	size := obj.Size()
	if size >= 0 {
		if offset >= size {
			return []byte{}, nil
		}
		if offset+length > size {
			length = size - offset
		}
	}
	reader, err := obj.Open(ctx, &fs.RangeOption{Start: offset, End: offset + length - 1})
	if err != nil {
		dropCachedRangeObject(remotePath)
		return nil, fmt.Errorf("failed to open range: %w", err)
	}
	defer reader.Close()
	buf := make([]byte, length)
	n, err := io.ReadFull(reader, buf)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		dropCachedRangeObject(remotePath)
		return nil, fmt.Errorf("failed to read range: %w", err)
	}
	return buf[:n], nil
}

// cryptEtagUnverifiable remembers the crypt remotes whose storage answered
// an upload with a hash that is not the MD5 of the bytes it was sent.
//
// crypt can't know the MD5 of its ciphertext before sending it, so S3 gets
// no Content-MD5 and stores no md5chksum; crypt then hashes what it sent and
// compares that with the object's hash, which for S3 is the ETag. Some
// S3-compatible buckets (iDrive E2 among them — the same quirk the Request
// Files path and scheduled syncs already work around with IgnoreChecksum)
// return an ETag that is not a content MD5, so the compare
// fails on every upload, crypt deletes the object, and the File Provider
// reports -2005 for even a 7-byte file.
//
// Skipping that one compare costs a crypt remote nothing: every ciphertext
// block is authenticated and fails to decrypt if a byte changed, and
// RcatSize still checks the size. Remotes whose hashes do match keep the
// check, and nothing here touches plain (non-crypt) remotes.
var cryptEtagUnverifiable sync.Map // remote name -> struct{}

// isCryptEtagMismatch matches crypt's post-upload check
// ("corrupted on transfer: md5 encrypted hashes differ ...") and nothing else.
func isCryptEtagMismatch(err error) bool {
	return err != nil && strings.Contains(err.Error(), "encrypted hashes differ")
}

// isRcatHashMismatch matches rcat's own post-upload check, which rclone
// 1.76.0 added ("corrupted on transfer: md5 hashes differ src ... vs dst ...")
// and which deletes the object before uploadVerified can read it back. A
// service whose reported hash is not a content hash (iDrive E2's ETags) trips
// it on every upload, so the upload is redone without that compare and
// uploadVerified decides from the stored bytes.
func isRcatHashMismatch(err error) bool {
	return err != nil && !isCryptEtagMismatch(err) && strings.Contains(err.Error(), "hashes differ")
}

// rcatSizeFromFile streams file to dstFs/dstPath through pr. If the remote is
// a crypt whose storage can't confirm the ciphertext hash (see
// cryptEtagUnverifiable), it uploads again from the start without that
// compare and remembers the remote so later uploads go straight there.
func rcatSizeFromFile(ctx context.Context, dstFs fs.Fs, remoteName string, dstPath string, file *os.File, pr *progressReader, size int64, modTime time.Time) (fs.Object, error) {
	ignoreCtx, ignoreCI := fs.AddConfig(ctx)
	ignoreCI.IgnoreChecksum = true

	if _, known := cryptEtagUnverifiable.Load(remoteName); known {
		return operations.RcatSize(ignoreCtx, dstFs, dstPath, pr, size, modTime, nil)
	}
	if _, known := serviceHashUnverifiable.Load(remoteName); known {
		// Its hashes are already known not to describe the content;
		// uploadVerified checks the stored bytes instead.
		return operations.RcatSize(ignoreCtx, dstFs, dstPath, pr, size, modTime, nil)
	}

	obj, err := operations.RcatSize(ctx, dstFs, dstPath, pr, size, modTime, nil)
	switch {
	case isCryptEtagMismatch(err):
		fmt.Printf("[FPE-Go] ⚠️ %s can't confirm crypt ciphertext hashes (%v); uploading again without that check\n", remoteName, err)
	case isRcatHashMismatch(err):
		fmt.Printf("[FPE-Go] ⚠️ %s reports a hash that doesn't match what was sent (%v); uploading again and checking the stored bytes instead\n", remoteName, err)
	default:
		return obj, err
	}

	if _, seekErr := file.Seek(0, io.SeekStart); seekErr != nil {
		return nil, err
	}
	pr.bytesRead = 0
	obj, retryErr := operations.RcatSize(ignoreCtx, dstFs, dstPath, pr, size, modTime, nil)
	if retryErr == nil && isCryptEtagMismatch(err) {
		cryptEtagUnverifiable.Store(remoteName, struct{}{})
	}
	return obj, retryErr
}

// hashObjectContent reads obj back from the service and hashes its bytes.
func hashObjectContent(ctx context.Context, obj fs.Object, ht hash.Type) (string, error) {
	in, err := obj.Open(ctx)
	if err != nil {
		return "", err
	}
	defer in.Close()
	sums, err := hash.StreamTypes(in, hash.NewHashSet(ht))
	if err != nil {
		return "", err
	}
	return sums[ht], nil
}

// verifiedUploadMaxBytes bounds the extra reads uploadVerified does: bigger
// files get the size check only.
const verifiedUploadMaxBytes = 256 << 20

// hashFile returns the file's hash of type ht, reading from the start.
func hashFile(file *os.File, ht hash.Type) (string, error) {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	sums, err := hash.StreamTypes(file, hash.NewHashSet(ht))
	if err != nil {
		return "", err
	}
	return sums[ht], nil
}

// uploadVerified uploads file and checks that what arrived is what the file
// holds. The file is hashed before and after the upload: if it changed while
// being read (the File Provider hands over a staged copy, and a tail read
// early came back as zeros once), the upload is redone from the settled file.
// When the service reports a hash of its own, that must match too. Up to
// three attempts; a copy that still doesn't match is an error, never a silent
// success.
func uploadVerified(ctx context.Context, dstFs fs.Fs, remoteName string, dstPath string, file *os.File, pr *progressReader, size int64, modTime time.Time) error {
	ht := dstFs.Hashes().GetOne()
	localType := ht
	if localType == hash.None {
		localType = hash.MD5
	}
	var lastErr error
	for attempt := 1; attempt <= 3; attempt++ {
		verify := size <= verifiedUploadMaxBytes
		var before string
		if verify {
			var err error
			if before, err = hashFile(file, localType); err != nil {
				return fmt.Errorf("failed to read source: %w", err)
			}
		}
		if _, err := file.Seek(0, io.SeekStart); err != nil {
			return fmt.Errorf("failed to rewind source: %w", err)
		}
		pr.bytesRead = 0

		obj, err := rcatSizeFromFile(ctx, dstFs, remoteName, dstPath, file, pr, size, modTime)
		if err != nil {
			return err
		}
		if obj != nil && obj.Size() >= 0 && obj.Size() != size {
			lastErr = fmt.Errorf("uploaded %d bytes but the service stored %d", size, obj.Size())
		} else if !verify {
			return nil
		} else if after, err := hashFile(file, localType); err != nil {
			return fmt.Errorf("failed to re-read source: %w", err)
		} else if after != before {
			lastErr = fmt.Errorf("the file changed while it was uploading")
		} else if remoteSum := objectHash(ctx, obj, remoteName, ht); remoteSum == "" || strings.EqualFold(remoteSum, before) {
			return nil
		} else if stored, readErr := hashObjectContent(ctx, obj, localType); readErr == nil && stored == before {
			// The bytes are right; the service's hash isn't a content hash
			// (iDrive E2's ETags, for one). Stop asking it.
			fmt.Printf("[FPE-Go] %s reports %v %s for content %s; not using its hashes\n", remoteName, ht, remoteSum, before)
			serviceHashUnverifiable.Store(remoteName, struct{}{})
			return nil
		} else if readErr != nil {
			lastErr = fmt.Errorf("the service's %v doesn't match and the upload couldn't be read back: %w", ht, readErr)
		} else {
			lastErr = fmt.Errorf("the stored copy's %v is %s, the file's is %s", localType, stored, before)
		}

		fmt.Printf("[FPE-Go] ⚠️ upload attempt %d of %s not verified: %v\n", attempt, dstPath, lastErr)
		if info, statErr := file.Stat(); statErr == nil {
			size, modTime = info.Size(), info.ModTime()
			pr.totalBytes = size
		}
	}
	return fmt.Errorf("upload not verified: %w", lastErr)
}

// lingerForProgress gives the Swift progress monitor (it polls every 0.5 s) a moment to read the
// 100% update, but only for an upload long enough for a progress bar to have been shown. The pause
// used to run after EVERY upload, so a hundred small files cost fifty seconds of sleeping on top
// of the transfers (iOS always takes this path; the Files app waits for each create).
func lingerForProgress(started time.Time) {
	if time.Since(started) < time.Second {
		return
	}
	time.Sleep(500 * time.Millisecond)
}

// serviceHashUnverifiable remembers remotes whose reported hash turned out not
// to be a hash of the content they store.
var serviceHashUnverifiable sync.Map // remote name -> struct{}

func objectHash(ctx context.Context, obj fs.Object, remoteName string, ht hash.Type) string {
	if obj == nil || ht == hash.None {
		return ""
	}
	if _, skip := serviceHashUnverifiable.Load(remoteName); skip {
		return ""
	}
	sum, err := obj.Hash(ctx, ht)
	if err != nil {
		return ""
	}
	return sum
}

// WriteFileStream writes a file to a remote in streaming fashion with minimal memory usage
// Uses direct file streaming with 16KB chunks to minimize memory footprint
// sourcePath: local source file path
// remotePath: full remote path like "remote:path/to/file"
// progressPath: path where progress file should be written (passed from Swift)
// Returns: error if any
func WriteFileStream(sourcePath string, remotePath string, progressPath string) error {
	ctx := context.Background()

	fmt.Printf("[FPE-Go] WriteFileStream called with sourcePath=%s, remotePath=%s, progressPath=%s\n", sourcePath, remotePath, progressPath)

	// Open source file directly
	sourceFile, err := os.Open(sourcePath)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to open source file: %v\n", err)
		return fmt.Errorf("failed to open source file: %w", err)
	}
	defer sourceFile.Close()

	// Get file info
	fileInfo, err := sourceFile.Stat()
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to stat source file: %v\n", err)
		return fmt.Errorf("failed to stat source file: %w", err)
	}

	fileSize := fileInfo.Size()
	fmt.Printf("[FPE-Go] Source file size: %d bytes\n", fileSize)

	// Split remote and destination path
	remoteName, dstPath := splitFsRootAndPath(remotePath)

	// Get the destination filesystem
	dstFs, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create destination filesystem: %v\n", err)
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	// Force minimal memory usage in config
	ci := fs.GetConfig(ctx)
	ci.StatsOneLineDate = false
	ci.StatsOneLine = false
	ci.BufferSize = fs.SizeSuffix(16 * 1024)    // 16KB buffer
	ci.StreamingUploadCutoff = fs.SizeSuffix(0) // Always stream
	ci.MultiThreadStreams = 0                   // Disable multi-threading

	// An empty progressPath means nobody is watching this upload (the caller skips the bar for
	// small files): no progress file is written, polled or removed.
	if progressPath != "" {
		// Clean up any stale progress file from previous upload
		os.Remove(progressPath)
		fmt.Printf("[FPE-Go] 🗑️ Cleaned up stale progress file: %s\n", progressPath)

		// Write initial 0% progress
		initialProgress := fmt.Sprintf("%s|0|%d|0.0", dstPath, fileSize)
		err = os.WriteFile(progressPath, []byte(initialProgress), 0644)
		if err != nil {
			fmt.Printf("[FPE-Go] ⚠️ Failed to write initial progress: %v\n", err)
		} else {
			fmt.Printf("[FPE-Go] 📊 Wrote initial progress: 0%%\n")
		}
	}

	// Wrap source file in a progress-tracking reader so the Swift progress monitor
	// sees real-time byte counts as Rcat streams the upload in small chunks
	pr := &progressReader{
		reader:       sourceFile,
		totalBytes:   fileSize,
		progressPath: progressPath,
		fileName:     dstPath,
		lastUpdate:   time.Now(),
	}

	// Use RcatSize — we know the file size, so this uses Put() directly
	// which avoids Rcat's buffering/streaming logic that can hang in FPE
	uploadStarted := time.Now()
	err = uploadVerified(ctx, dstFs, remoteName, dstPath, sourceFile, pr, fileSize, fileInfo.ModTime())

	// Write final progress before cleanup
	if err == nil && progressPath != "" {
		finalProgress := fmt.Sprintf("%s|%d|%d|100.0", dstPath, fileSize, fileSize)
		_ = os.WriteFile(progressPath, []byte(finalProgress), 0644)
		lingerForProgress(uploadStarted)
	}

	// Clean up progress file when done
	if progressPath != "" {
		os.Remove(progressPath)
	}

	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to upload: %v\n", err)
		return fmt.Errorf("failed to upload: %w", err)
	}

	fmt.Printf("[FPE-Go] ✅ Uploaded successfully: %s (%d bytes)\n", dstPath, fileSize)
	return nil
}

// WriteFileStreamWithBackup uploads a file with optional versioning backup
// If backupDir is non-empty and the destination file already exists, it will be backed up first
// This enables Time Machine-like versioning for all file operations
// sourcePath: local source file path
// remotePath: full remote path like "remote:path/to/file"
// backupDir: backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
// progressPath: path where progress file should be written (passed from Swift)
// Returns: error if any
//
//export WriteFileStreamWithBackup
func WriteFileStreamWithBackup(sourcePath string, remotePath string, backupDir string, progressPath string) error {
	ctx := context.Background()

	fmt.Printf("[FPE-Go] WriteFileStreamWithBackup called: src=%s, dst=%s, backupDir=%s\n", sourcePath, remotePath, backupDir)

	// Parse remote path
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return fmt.Errorf("invalid remote path format: %s", remotePath)
	}
	remoteName := remotePath[:colonIdx+1]
	dstPath := remotePath[colonIdx+1:]

	// Get destination filesystem
	dstFs, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create destination filesystem: %v\n", err)
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	// If backupDir is provided, check if destination exists and back it up
	if backupDir != "" {
		dstObj, dstErr := dstFs.NewObject(ctx, dstPath)
		if dstErr == nil {
			// Destination exists - back it up before overwriting
			fmt.Printf("[FPE-Go] 🔒 Destination exists, creating versioning backup...\n")

			// Parse backup dir path
			backupColonIdx := strings.Index(backupDir, ":")
			if backupColonIdx < 0 {
				return fmt.Errorf("invalid backup dir format: %s", backupDir)
			}
			backupRemote := backupDir[:backupColonIdx+1]
			backupPath := backupDir[backupColonIdx+1:]

			backupFs, err := getFs(ctx, backupRemote)
			if err != nil {
				fmt.Printf("[FPE-Go] ❌ Failed to create backup filesystem: %v\n", err)
				return fmt.Errorf("failed to create backup filesystem: %w", err)
			}

			// Calculate relative path from top-level folder
			// dstPath is like "lestone/Documents/file.txt"
			// backupPath is like "lestone/.lestone-versioning/2024-01-15"
			// We want to create "lestone/.lestone-versioning/2024-01-15/Documents/file.txt"
			pathParts := strings.Split(dstPath, "/")
			var relativePath string
			if len(pathParts) > 1 {
				// Get everything after the top-level folder
				relativePath = strings.Join(pathParts[1:], "/")
			} else {
				relativePath = dstPath
				if lastSlash := strings.LastIndex(relativePath, "/"); lastSlash >= 0 {
					relativePath = relativePath[lastSlash+1:]
				}
			}

			backupFilePath := backupPath + "/" + relativePath
			fmt.Printf("[FPE-Go] 🔒 Backup path: %s (relativePath=%s)\n", backupFilePath, relativePath)

			// Create backup directory structure
			backupFileDir := backupFilePath
			if lastSlash := strings.LastIndex(backupFilePath, "/"); lastSlash >= 0 {
				backupFileDir = backupFilePath[:lastSlash]
			}
			err = operations.Mkdir(ctx, backupFs, backupFileDir)
			if err != nil && err != fs.ErrorDirExists {
				fmt.Printf("[FPE-Go] ⚠️ Failed to create backup directory (continuing): %v\n", err)
			}

			// Copy existing file to backup location
			_, err = operations.Copy(ctx, backupFs, nil, backupFilePath, dstObj)
			if err != nil {
				fmt.Printf("[FPE-Go] ⚠️ Failed to create backup (continuing with upload): %v\n", err)
				// Don't fail the upload just because backup failed
			} else {
				fmt.Printf("[FPE-Go] ✅ Created versioning backup at: %s\n", backupFilePath)
			}
		}
	}

	// Open source file
	sourceFile, err := os.Open(sourcePath)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to open source file: %v\n", err)
		return fmt.Errorf("failed to open source file: %w", err)
	}
	defer sourceFile.Close()

	// Get file info
	fileInfo, err := sourceFile.Stat()
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to stat source file: %v\n", err)
		return fmt.Errorf("failed to stat source file: %w", err)
	}

	fileSize := fileInfo.Size()
	fmt.Printf("[FPE-Go] Source file size: %d bytes\n", fileSize)

	// Force minimal memory usage
	ci := fs.GetConfig(ctx)
	ci.BufferSize = fs.SizeSuffix(16 * 1024)
	ci.StreamingUploadCutoff = fs.SizeSuffix(0)
	ci.MultiThreadStreams = 0

	if progressPath != "" {
		// Clean up any stale progress file
		os.Remove(progressPath)

		// Write initial progress
		initialProgress := fmt.Sprintf("%s|0|%d|0.0", dstPath, fileSize)
		os.WriteFile(progressPath, []byte(initialProgress), 0644)
	}

	// Wrap source file in a progress-tracking reader for real-time progress updates
	pr := &progressReader{
		reader:       sourceFile,
		totalBytes:   fileSize,
		progressPath: progressPath,
		fileName:     dstPath,
		lastUpdate:   time.Now(),
	}

	// Upload the file — use RcatSize since we know the size
	uploadStarted := time.Now()
	err = uploadVerified(ctx, dstFs, remoteName, dstPath, sourceFile, pr, fileSize, fileInfo.ModTime())

	// Write final progress before cleanup
	if err == nil && progressPath != "" {
		finalProgress := fmt.Sprintf("%s|%d|%d|100.0", dstPath, fileSize, fileSize)
		_ = os.WriteFile(progressPath, []byte(finalProgress), 0644)
		lingerForProgress(uploadStarted)
	}

	// Clean up progress file
	if progressPath != "" {
		os.Remove(progressPath)
	}

	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to upload: %v\n", err)
		return fmt.Errorf("failed to upload: %w", err)
	}

	fmt.Printf("[FPE-Go] ✅ Uploaded successfully with versioning: %s (%d bytes)\n", dstPath, fileSize)
	return nil
}

// RenameFile renames or moves a file/directory
// srcRemotePath: source path like "remote:path/to/source"
// dstRemotePath: destination path like "remote:path/to/dest"
// Returns: error if any

// splitRemoteRoot splits "remote:path/to/thing" into the remote root
// ("remote:") and the path relative to it ("path/to/thing").
//
// `fspath.Split` cannot be used for this: it returns (parent, leaf), so on a
// path with slashes it hands back a parent DIRECTORY where callers expect a
// remote name. Every place that needs remote-vs-path must parse the first
// colon itself, which is what ListPaginated does and what this centralises.
// splitFsRootAndPath splits a full path into the Fs to open and a path
// RELATIVE to that Fs.
//
// For a remote path the Fs is the REMOTE ROOT and the remainder is the whole
// relative path — deliberately NOT the parent directory, which is what
// `fspath.Split` returns (it splits parent+leaf, exactly like filepath.Split).
//
// This matters because Fs instances are cached by this very string. Keying on
// the parent means ONE CACHED BACKEND PER DIRECTORY, so a backup that walks
// thousands of directories builds thousands of ~5 MB backends and holds every
// one of them until it expires. Keying on the root means one backend per
// remote, shared by every operation against it.
//
// Measured on a live macOS session: 861 backends / 4.5 GB with no cache at
// all; 62 backends / 626 MB once cached but still keyed per directory; the
// per-directory keying is the remainder that this removes.
//
// Local paths have no remote to root at, so they keep the parent+leaf
// behaviour — and this is not academic: `CopyTo` is handed a local temp file
// as its source, and rooting that at "" would break every upload.
func splitFsRootAndPath(fullPath string) (fsString string, relPath string) {
	colon := strings.Index(fullPath, ":")
	slash := strings.IndexAny(fullPath, "/\\")
	if colon >= 0 && (slash < 0 || colon < slash) {
		return fullPath[:colon+1], strings.Trim(fullPath[colon+1:], "/")
	}
	parent, leaf, _ := fspath.Split(fullPath)
	return parent, leaf
}

func splitRemoteRoot(remotePath string) (root string, rel string, ok bool) {
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return "", "", false
	}
	return remotePath[:colonIdx+1], strings.Trim(remotePath[colonIdx+1:], "/"), true
}

func RenameFile(srcRemotePath string, dstRemotePath string) error {
	ctx := context.Background()

	fmt.Printf("[FPE-Go] RenameFile called with src=%s, dst=%s\n", srcRemotePath, dstRemotePath)

	// Split source remote and path
	srcRemoteName, srcPath := splitFsRootAndPath(srcRemotePath)

	// Get source filesystem
	srcFs, err := getFs(ctx, srcRemoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create source filesystem: %v\n", err)
		return fmt.Errorf("failed to create source filesystem: %w", err)
	}

	// Split destination remote and path
	dstRemoteName, dstPath := splitFsRootAndPath(dstRemotePath)

	// Get destination filesystem
	dstFs, err := getFs(ctx, dstRemoteName)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to create destination filesystem: %v\n", err)
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	// Try to get the source as a file object first
	srcObj, err := srcFs.NewObject(ctx, srcPath)
	if err == nil {
		// It's a file - use Move operation for files
		fmt.Printf("[FPE-Go] Moving file: %s -> %s\n", srcPath, dstPath)
		_, err = operations.Move(ctx, dstFs, nil, dstPath, srcObj)
		if err != nil {
			fmt.Printf("[FPE-Go] ❌ Failed to move file: %v\n", err)
			return fmt.Errorf("failed to move file: %w", err)
		}
		fmt.Printf("[FPE-Go] ✅ File moved successfully\n")
		return nil
	}

	// If getting object failed, it might be a directory.
	//
	// SAME-REMOTE TEST, DONE ON THE REMOTE
	// ------------------------------------
	// This used to compare `srcRemoteName == dstRemoteName` from
	// `fspath.Split`, which does NOT split remote-from-path: it splits a path
	// into PARENT and LEAF, exactly like filepath.Split. (ListPaginated above
	// already notes the same trap and parses the colon by hand.) So the test
	// was comparing two parent DIRECTORIES — for the reshape's own moves,
	// ".../Apps/" against ".../com~apple~CloudDocs/" — which are never equal.
	//
	// The consequence was invisible and expensive: DirMove was never even
	// attempted, not once, and every folder move fell through to the
	// list+move walk below. Measured on a real destination: 16,000+ individual
	// server-side file moves and eight hours for what pcloud can do as a
	// single rename. The log said "Moving directory via list+move" and never
	// said why, because the branch that would have explained itself never ran.
	srcRemoteRoot, srcRel, srcOK := splitRemoteRoot(srcRemotePath)
	dstRemoteRoot, dstRel, dstOK := splitRemoteRoot(dstRemotePath)
	if srcOK && dstOK && srcRemoteRoot == dstRemoteRoot {
		fmt.Printf("[FPE-Go] Attempting directory move (same remote %s): %s -> %s\n",
			srcRemoteRoot, srcRel, dstRel)

		// DirMove takes paths relative to the Fs it is called on, so both must
		// be resolved against the REMOTE ROOT — not against either parent.
		rootFs, rootErr := getFs(ctx, srcRemoteRoot)
		if rootErr != nil {
			fmt.Printf("[FPE-Go] ⚠️ Could not open remote root %s: %v\n", srcRemoteRoot, rootErr)
		} else if do := rootFs.Features().DirMove; do != nil {
			err = do(ctx, rootFs, srcRel, dstRel)
			if err == nil {
				fmt.Printf("[FPE-Go] ✅ Directory moved successfully using DirMove\n")
				return nil
			}
			// Falling back is correct — DirMove refuses when the destination
			// already exists, and merging into it genuinely does need a walk —
			// but it must SAY SO. A silent degradation from one API call to a
			// hundred thousand is the difference between seconds and hours.
			fmt.Printf("[FPE-Go] ⚠️ DirMove failed: %v, falling back to per-item move\n", err)
		} else {
			fmt.Printf("[FPE-Go] ⚠️ Backend has no DirMove; falling back to per-item move\n")
		}
	}

	// Either cross-remote move or DirMove not supported - use list+move+delete approach
	fmt.Printf("[FPE-Go] Moving directory via list+move: %s -> %s\n", srcRemotePath, dstRemotePath)

	// NO SECOND Fs ROOTED AT THIS DIRECTORY.
	//
	// This used to open a filesystem AT the source directory, which is one
	// cached backend per directory — and this function RECURSES into every
	// subdirectory, so a single folder move built one for each level and each
	// sibling. It was the heaviest source of the growth described on the
	// fs/cache import. The remote-root Fs opened above answers the same
	// question with a relative listing, and it is shared by the whole walk.
	//
	// A directory that is not there now surfaces from the listing below as
	// `fs.ErrorDirNotFound` instead of from a failed Fs construction. Same
	// outcome, same message, one backend instead of thousands.

	// List all entries in source directory (non-recursive - just this level)
	fmt.Printf("[FPE-Go] Listing directory contents...\n")
	entries, err := srcFs.List(ctx, srcPath)
	if err != nil {
		if errors.Is(err, fs.ErrorDirNotFound) {
			fmt.Printf("[FPE-Go] ❌ Source is neither file nor directory: %v\n", err)
			return fmt.Errorf("source not found (neither file nor directory): %w", err)
		}
		fmt.Printf("[FPE-Go] ❌ Failed to list directory: %v\n", err)
		return fmt.Errorf("failed to list directory: %w", err)
	}

	// Create the destination directory only now that the source is known to
	// be a directory. It used to be created before the listing, so renaming
	// something that wasn't there failed with "source not found" AND left an
	// empty folder at the destination name behind.
	err = operations.Mkdir(ctx, dstFs, dstPath)
	if err != nil && err != fs.ErrorDirExists {
		fmt.Printf("[FPE-Go] ❌ Failed to create destination directory: %v\n", err)
		return fmt.Errorf("failed to create destination directory: %w", err)
	}

	fmt.Printf("[FPE-Go] Found %d entries to move\n", len(entries))

	// Process subdirectories recursively, files directly.
	//
	// srcFs is the REMOTE ROOT, so an entry's Remote() is its whole path from
	// the root ("top/old/sub"), not its name. Appending that to the destination
	// nested the old path inside the new folder (dst/top/old/sub/...), which is
	// what every folder rename on a bucket remote (S3, B2, crypt over them)
	// did. Only the last component belongs after the destination.
	for _, entry := range entries {
		if dir, ok := entry.(fs.Directory); ok {
			// It's a subdirectory - recursively move it
			dirName := path.Base(dir.Remote())
			subSrcPath := srcRemotePath + "/" + dirName
			subDstPath := dstRemotePath + "/" + dirName
			fmt.Printf("[FPE-Go] Recursively moving subdirectory: %s -> %s\n", subSrcPath, subDstPath)
			err = RenameFile(subSrcPath, subDstPath)
			if err != nil {
				fmt.Printf("[FPE-Go] ❌ Failed to move subdirectory %s: %v\n", dirName, err)
				return fmt.Errorf("failed to move subdirectory %s: %w", dirName, err)
			}
		} else if obj, ok := entry.(fs.Object); ok {
			// It's a file - move it
			fileName := path.Base(obj.Remote())
			dstFilePath := dstPath + "/" + fileName
			fmt.Printf("[FPE-Go] Moving file: %s -> %s\n", fileName, dstFilePath)
			_, err = operations.Move(ctx, dstFs, nil, dstFilePath, obj)
			if err != nil {
				fmt.Printf("[FPE-Go] ❌ Failed to move file %s: %v\n", fileName, err)
				return fmt.Errorf("failed to move file %s: %w", fileName, err)
			}
		}
	}

	// Delete the source directory
	//
	// THIS RETURNS SUCCESS EVEN WHEN THE PURGE BELOW FAILS, AND CALLERS MUST
	// NOT TREAT A NIL RETURN AS "THE SOURCE IS GONE".
	//
	// The reasoning ("the move succeeded") is defensible for the bytes and
	// wrong for the caller: what comes back is indistinguishable from a clean
	// whole-folder move, so anything that then assumes the source path is free
	// is working from a false premise. That is what stopped the iCloud reshape
	// at step 1 of 25 on a real destination — an empty husk at the source, a
	// step already counted as done, and a verification several frames later
	// announcing "two copies may exist" about a folder with nothing in it.
	//
	// The reshape now confirms by listing instead of by return value
	// (`moveFolder` in ICloudDestinationReshape.swift). Changing the contract
	// here would need every caller — the file browser's rename included —
	// audited for what a failed move should mean to it, so the honest fix is
	// this note plus verification at the call sites, not a quiet change of
	// meaning underneath them.
	fmt.Printf("[FPE-Go] Deleting source directory...\n")
	err = operations.Purge(ctx, srcFs, srcPath)
	if err != nil {
		fmt.Printf("[FPE-Go] ⚠️ Failed to delete source directory: %v\n", err)
		// Don't fail since the move succeeded
		fmt.Printf("[FPE-Go] ⚠️ Files were moved but source directory wasn't deleted\n")
	}

	fmt.Printf("[FPE-Go] ✅ Directory moved successfully\n")
	return nil
}

// RenameFileWithBackup renames/moves a file with optional versioning backup
// If backupDir is non-empty and the destination file exists, it will be backed up first
// srcRemotePath: source path like "remote:path/to/src"
// dstRemotePath: destination path like "remote:path/to/dst"
// backupDir: backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
// Returns: error if any
//
//export RenameFileWithBackup
func RenameFileWithBackup(srcRemotePath string, dstRemotePath string, backupDir string) error {
	ctx := context.Background()

	fmt.Printf("[FPE-Go] RenameFileWithBackup called: %s -> %s (backupDir=%s)\n", srcRemotePath, dstRemotePath, backupDir)

	// If no backup dir is provided, just use the regular RenameFile
	if backupDir == "" {
		return RenameFile(srcRemotePath, dstRemotePath)
	}

	// Split destination remote and path
	dstRemoteName, dstPath := splitFsRootAndPath(dstRemotePath)

	// Get destination filesystem
	dstFs, err := getFs(ctx, dstRemoteName)
	if err != nil {
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	// Check if destination file already exists
	dstObj, dstErr := dstFs.NewObject(ctx, dstPath)
	if dstErr == nil {
		// Destination file exists - back it up before the move
		fmt.Printf("[FPE-Go] 🔒 Destination exists, creating versioning backup...\n")

		// Parse backup dir path
		backupColonIdx := strings.Index(backupDir, ":")
		if backupColonIdx < 0 {
			return fmt.Errorf("invalid backup dir format: %s", backupDir)
		}
		backupRemote := backupDir[:backupColonIdx+1]
		backupPath := backupDir[backupColonIdx+1:]

		backupFs, err := getFs(ctx, backupRemote)
		if err != nil {
			fmt.Printf("[FPE-Go] ⚠️ Failed to create backup filesystem (continuing with move): %v\n", err)
		} else {
			// Calculate relative path from top-level folder
			pathParts := strings.Split(dstPath, "/")
			var relativePath string
			if len(pathParts) > 1 {
				relativePath = strings.Join(pathParts[1:], "/")
			} else {
				relativePath = dstPath
				if lastSlash := strings.LastIndex(relativePath, "/"); lastSlash >= 0 {
					relativePath = relativePath[lastSlash+1:]
				}
			}

			backupFilePath := backupPath + "/" + relativePath
			fmt.Printf("[FPE-Go] 🔒 Backup path: %s\n", backupFilePath)

			// Create backup directory structure
			backupFileDir := backupFilePath
			if lastSlash := strings.LastIndex(backupFilePath, "/"); lastSlash >= 0 {
				backupFileDir = backupFilePath[:lastSlash]
			}
			operations.Mkdir(ctx, backupFs, backupFileDir)

			// Copy destination file to backup location
			_, copyErr := operations.Copy(ctx, backupFs, nil, backupFilePath, dstObj)
			if copyErr != nil {
				fmt.Printf("[FPE-Go] ⚠️ Failed to create backup (continuing with move): %v\n", copyErr)
			} else {
				fmt.Printf("[FPE-Go] ✅ Created versioning backup at: %s\n", backupFilePath)
			}
		}
	} else {
		fmt.Printf("[FPE-Go] Destination doesn't exist, no backup needed\n")
	}

	// Now perform the rename/move
	return RenameFile(srcRemotePath, dstRemotePath)
}

// DeleteFile deletes a file or directory
// remotePath: full path like "remote:path/to/file"
// isDir: true if deleting a directory
// Returns: error if any
func DeleteFile(remotePath string, isDir bool) error {
	ctx := context.Background()

	// Split remote and path
	remoteName, objPath := splitFsRootAndPath(remotePath)

	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return fmt.Errorf("failed to create filesystem: %w", err)
	}

	if isDir {
		// For directories, use Purge to delete recursively
		err = operations.Purge(ctx, fsInfo, objPath)
	} else {
		// For files, get the object and delete it
		obj, getErr := fsInfo.NewObject(ctx, objPath)
		switch {
		case errors.Is(getErr, fs.ErrorObjectNotFound) && isPrefixDir(ctx, fsInfo, objPath):
			err = operations.Purge(ctx, fsInfo, objPath)
		case getErr != nil:
			return fmt.Errorf("failed to get object: %w", getErr)
		default:
			err = obj.Remove(ctx)
		}
	}

	if err != nil {
		return fmt.Errorf("failed to delete: %w", err)
	}

	return nil
}

// isPrefixDir reports whether objPath, which just failed a file lookup with
// "object not found", is a folder with something in it.
//
// The File Provider deletes by identifier and doesn't say whether the item is
// a folder, so RemoteFiles.delete tries a file delete first and falls back to
// a folder delete only when the error mentions a directory. Remotes with real
// folders (local, pCloud, SFTP) say "is a directory" for a folder. Bucket
// remotes (S3 and crypt over S3, B2, ...) have no folders, only key
// prefixes, so the file lookup says "object not found", which Swift reads as
// "already gone". A Finder `rm -r`, which fileproviderd sends as one
// recursive delete of the folder, then reported success and left every file
// inside on the remote.
func isPrefixDir(ctx context.Context, f fs.Fs, objPath string) bool {
	entries, err := f.List(ctx, objPath)
	return err == nil && len(entries) > 0
}

// DeleteFileWithBackup deletes a file with optional versioning backup
// If backupDir is non-empty and the file exists, it will be backed up first before deletion
// remotePath: full path like "remote:path/to/delete"
// backupDir: backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
// isDir: true if deleting a directory (directories don't get backed up, just deleted)
// Returns: error if any
//
//export DeleteFileWithBackup
func DeleteFileWithBackup(remotePath string, backupDir string, isDir bool) error {
	ctx := context.Background()

	fmt.Printf("[FPE-Go] DeleteFileWithBackup called: %s (isDir=%t, backupDir=%s)\n", remotePath, isDir, backupDir)

	// Parse remote path
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return fmt.Errorf("invalid remote path format: %s", remotePath)
	}
	remoteName := remotePath[:colonIdx+1]
	objPath := remotePath[colonIdx+1:]

	// Get filesystem
	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return fmt.Errorf("failed to create filesystem: %w", err)
	}

	if isDir {
		// Directories don't get backed up - just delete
		fmt.Printf("[FPE-Go] Deleting directory (no backup for directories)\n")
		err = operations.Purge(ctx, fsInfo, objPath)
		if err != nil {
			fmt.Printf("[FPE-Go] ❌ Failed to purge directory: %v\n", err)
			return fmt.Errorf("failed to purge directory: %w", err)
		}
		fmt.Printf("[FPE-Go] ✅ Directory deleted successfully\n")
		return nil
	}

	// For files, check if backup is needed
	obj, err := fsInfo.NewObject(ctx, objPath)
	if errors.Is(err, fs.ErrorObjectNotFound) && isPrefixDir(ctx, fsInfo, objPath) {
		fmt.Printf("[FPE-Go] %s is a folder, deleting it (no backup for directories)\n", objPath)
		if err := operations.Purge(ctx, fsInfo, objPath); err != nil {
			return fmt.Errorf("failed to purge directory: %w", err)
		}
		return nil
	}
	if err != nil {
		// File doesn't exist - nothing to back up or delete
		fmt.Printf("[FPE-Go] ⚠️ File not found: %v\n", err)
		return fmt.Errorf("failed to get object: %w", err)
	}

	// If backupDir is provided, back up the file before deleting
	if backupDir != "" {
		fmt.Printf("[FPE-Go] 🔒 Creating versioning backup before delete...\n")

		// Parse backup dir path
		backupColonIdx := strings.Index(backupDir, ":")
		if backupColonIdx < 0 {
			return fmt.Errorf("invalid backup dir format: %s", backupDir)
		}
		backupRemote := backupDir[:backupColonIdx+1]
		backupPath := backupDir[backupColonIdx+1:]

		backupFs, err := getFs(ctx, backupRemote)
		if err != nil {
			fmt.Printf("[FPE-Go] ⚠️ Failed to create backup filesystem (continuing with delete): %v\n", err)
		} else {
			// Calculate relative path from top-level folder
			pathParts := strings.Split(objPath, "/")
			var relativePath string
			if len(pathParts) > 1 {
				relativePath = strings.Join(pathParts[1:], "/")
			} else {
				relativePath = objPath
				if lastSlash := strings.LastIndex(relativePath, "/"); lastSlash >= 0 {
					relativePath = relativePath[lastSlash+1:]
				}
			}

			backupFilePath := backupPath + "/" + relativePath
			fmt.Printf("[FPE-Go] 🔒 Backup path: %s\n", backupFilePath)

			// Create backup directory structure
			backupFileDir := backupFilePath
			if lastSlash := strings.LastIndex(backupFilePath, "/"); lastSlash >= 0 {
				backupFileDir = backupFilePath[:lastSlash]
			}
			operations.Mkdir(ctx, backupFs, backupFileDir)

			// Copy file to backup location
			_, copyErr := operations.Copy(ctx, backupFs, nil, backupFilePath, obj)
			if copyErr != nil {
				fmt.Printf("[FPE-Go] ⚠️ Failed to create backup (continuing with delete): %v\n", copyErr)
			} else {
				fmt.Printf("[FPE-Go] ✅ Created versioning backup at: %s\n", backupFilePath)
			}
		}
	}

	// Delete the file
	err = obj.Remove(ctx)
	if err != nil {
		fmt.Printf("[FPE-Go] ❌ Failed to delete file: %v\n", err)
		return fmt.Errorf("failed to delete file: %w", err)
	}

	fmt.Printf("[FPE-Go] ✅ File deleted successfully\n")
	return nil
}

// MkDir creates a directory
// remotePath: full path like "remote:path/to/newdir"
// Returns: error if any
func MkDir(remotePath string) error {
	ctx := context.Background()

	// Split remote and path
	remoteName, dirPath := splitFsRootAndPath(remotePath)

	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return fmt.Errorf("failed to create filesystem: %w", err)
	}

	err = operations.Mkdir(ctx, fsInfo, dirPath)
	if err != nil {
		return fmt.Errorf("failed to create directory: %w", err)
	}

	return nil
}

// GeneratePublicLink generates a public link for a file or directory on a remote
// remotePath: full path like "remote:path/to/file"
// expire: optional expiration duration (e.g., "1h", "24h", "7d") - empty string for no expiration
// unlink: if true, remove the public link instead of creating one
// Returns: the public URL string, or error if not supported
func GeneratePublicLink(remotePath string, expire string, unlink bool) (string, error) {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] GeneratePublicLink called: %s (expire=%s, unlink=%t)\n", remotePath, expire, unlink)

	// Parse remote:path format manually to preserve the FULL path
	// fspath.Split incorrectly splits off the last component as a "filename"
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return "", fmt.Errorf("invalid remote path format: %s", remotePath)
	}
	remoteName := remotePath[:colonIdx+1] // e.g., "B2:"
	objPath := remotePath[colonIdx+1:]    // e.g., "lestone/Documents"

	fmt.Printf("[Rclone-Go] Parsed: remoteName=%s, objPath=%s\n", remoteName, objPath)

	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[Rclone-Go] ❌ Failed to create filesystem: %v\n", err)
		return "", fmt.Errorf("failed to create filesystem: %w", err)
	}

	// Parse expiration duration if provided
	var expireDuration fs.Duration
	if expire != "" {
		// Parse duration strings like "1h", "24h", "7d"
		parsed, parseErr := time.ParseDuration(expire)
		if parseErr != nil {
			// Try parsing as days (e.g., "7d" -> "168h")
			if len(expire) > 1 && expire[len(expire)-1] == 'd' {
				days := expire[:len(expire)-1]
				var numDays int
				_, scanErr := fmt.Sscanf(days, "%d", &numDays)
				if scanErr == nil {
					expireDuration = fs.Duration(time.Duration(numDays) * 24 * time.Hour)
				} else {
					return "", fmt.Errorf("invalid expiration format: %s", expire)
				}
			} else {
				return "", fmt.Errorf("invalid expiration format: %s", expire)
			}
		} else {
			expireDuration = fs.Duration(parsed)
		}
	}

	// Call operations.PublicLink to generate the link
	url, err := operations.PublicLink(ctx, fsInfo, objPath, expireDuration, unlink)
	if err != nil {
		fmt.Printf("[Rclone-Go] ❌ Failed to generate public link: %v\n", err)
		return "", fmt.Errorf("failed to generate public link: %w", err)
	}

	fmt.Printf("[Rclone-Go] ✅ Public link generated: %s\n", url)
	return url, nil
}

// SupportsPublicLink checks if a remote supports public link generation
// remoteName: name of the remote (e.g., "B2", "drive")
// Returns: true if the remote supports public links
func SupportsPublicLink(remoteName string) bool {
	ctx := context.Background()

	// Strip trailing colon if present
	if len(remoteName) > 0 && remoteName[len(remoteName)-1] == ':' {
		remoteName = remoteName[:len(remoteName)-1]
	}

	fmt.Printf("[Rclone-Go] SupportsPublicLink called for: %s\n", remoteName)

	fsInfo, err := getFs(ctx, remoteName+":")
	if err != nil {
		fmt.Printf("[Rclone-Go] ⚠️ Failed to create filesystem for capability check: %v\n", err)
		return false
	}

	// Check if the backend supports PublicLink feature
	if fsInfo.Features().PublicLink != nil {
		fmt.Printf("[Rclone-Go] ✅ Remote %s supports public links\n", remoteName)
		return true
	}

	fmt.Printf("[Rclone-Go] ❌ Remote %s does not support public links\n", remoteName)
	return false
}

// =============================================================================
// TIME PORTAL / VERSIONING FUNCTIONS
// =============================================================================

// ListBackupSnapshots scans a backup directory and returns all snapshot directories
// remotePath: base path to scan (e.g., "remote:folder/.folder-versioning")
// dateFormat: the date format used in directory names (e.g., "2006-01-02_15-04-05")
// Returns: JSON array of snapshot info [{path, timestamp, fileCount}]
func ListBackupSnapshots(remotePath string, dateFormat string) (string, error) {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] ListBackupSnapshots called: remotePath=%s, dateFormat=%s\n", remotePath, dateFormat)

	// Parse remote:path format properly - we need the FULL path, not split
	// fspath.Split splits off the last component as filename, but we want to list the directory
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return "", fmt.Errorf("invalid remote path format: %s", remotePath)
	}
	remoteName := remotePath[:colonIdx+1] // e.g., "B2:"
	dirPath := remotePath[colonIdx+1:]    // e.g., "lestone/.lestone-versioning"

	fmt.Printf("[Rclone-Go] Parsed: remoteName=%s, dirPath=%s\n", remoteName, dirPath)

	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		fmt.Printf("[Rclone-Go] ❌ Failed to create filesystem: %v\n", err)
		return "", fmt.Errorf("failed to create filesystem: %w", err)
	}

	// List the backup directory to find snapshot subdirectories
	entries, err := fsInfo.List(ctx, dirPath)
	if err != nil {
		// Directory might not exist yet - return empty array
		if strings.Contains(err.Error(), "directory not found") ||
			strings.Contains(err.Error(), "not found") {
			fmt.Printf("[Rclone-Go] Backup directory not found, returning empty list\n")
			return "[]", nil
		}
		fmt.Printf("[Rclone-Go] ❌ Failed to list backup directory: %v\n", err)
		return "", fmt.Errorf("failed to list backup directory: %w", err)
	}

	// All common date formats to try (Go format strings)
	// These correspond to the VersioningDateFormatPreset options in the app
	dateFormats := []string{
		dateFormat,            // Try the provided format first
		"2006-01-02_15-04-05", // yyyy-MM-dd_HH-mm-ss (underscore separator)
		"2006-01-02T15-04-05", // yyyy-MM-ddTHH-mm-ss (T separator with dashes)
		"2006-01-02T15:04:05", // yyyy-MM-ddTHH:mm:ss (ISO 8601 standard)
		"20060102T150405",     // yyyyMMddTHHmmss (compact)
		"20060102150405",      // yyyyMMddHHmmss (compact no T)
		"2006-01-02",          // yyyy-MM-dd (date only)
		"20060102",            // yyyyMMdd (date only compact)
		"01-02-2006",          // MM-dd-yyyy (US format)
		"01-02-2006_15-04-05", // MM-dd-yyyy_HH-mm-ss (US with time)
		"02-01-2006",          // dd-MM-yyyy (European format)
		"02-01-2006_15-04-05", // dd-MM-yyyy_HH-mm-ss (European with time)
	}

	// Build JSON result
	var builder strings.Builder
	builder.WriteString("[")
	firstItem := true

	for _, entry := range entries {
		dir, ok := entry.(fs.Directory)
		if !ok {
			continue // Skip files, only process directories
		}

		dirName := dir.Remote()
		// Extract just the directory name (not full path)
		if lastSlash := strings.LastIndex(dirName, "/"); lastSlash >= 0 {
			dirName = dirName[lastSlash+1:]
		}

		// Try to parse the directory name as a timestamp using multiple formats
		var timestamp time.Time
		var parseErr error
		parsed := false
		for _, format := range dateFormats {
			timestamp, parseErr = time.Parse(format, dirName)
			if parseErr == nil {
				parsed = true
				break
			}
		}
		if !parsed {
			fmt.Printf("[Rclone-Go] Skipping non-timestamp directory: %s\n", dirName)
			continue
		}

		// Count files in this snapshot (optional - for display)
		snapshotPath := dirPath + "/" + dirName
		fileCount := 0
		totalSize := int64(0)

		// Quick count of files in snapshot
		snapshotEntries, listErr := fsInfo.List(ctx, snapshotPath)
		if listErr == nil {
			for _, se := range snapshotEntries {
				if obj, ok := se.(fs.Object); ok {
					fileCount++
					totalSize += obj.Size()
				} else if _, ok := se.(fs.Directory); ok {
					fileCount++ // Count directories too
				}
			}
		}

		if !firstItem {
			builder.WriteString(",")
		}
		firstItem = false

		// Write snapshot info as JSON
		timestampStr := timestamp.Format(time.RFC3339)
		fmt.Fprintf(&builder, `{"path":"%s","timestamp":"%s","fileCount":%d,"totalSize":%d}`,
			snapshotPath, timestampStr, fileCount, totalSize)
	}

	builder.WriteString("]")

	result := builder.String()
	fmt.Printf("[Rclone-Go] ✅ Found snapshots: %s\n", result)
	return result, nil
}

// CopyWithBackup copies a file to destination, backing up the existing file first
// src: source path (e.g., "remote:path/to/source.txt")
// dst: destination path (e.g., "remote:path/to/dest.txt")
// backupDir: where to put the backup of existing dest (e.g., "remote:path/.versioning/2024-01-15")
// Returns: error if any
func CopyWithBackup(src string, dst string, backupDir string) error {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] CopyWithBackup called: src=%s, dst=%s, backupDir=%s\n", src, dst, backupDir)

	// Parse remote:path format manually to preserve the FULL paths
	// fspath.Split incorrectly splits off the last component as a "filename"
	srcColonIdx := strings.Index(src, ":")
	dstColonIdx := strings.Index(dst, ":")
	backupColonIdx := strings.Index(backupDir, ":")

	if srcColonIdx < 0 || dstColonIdx < 0 || backupColonIdx < 0 {
		return fmt.Errorf("invalid path format - missing colon")
	}

	srcRemote := src[:srcColonIdx+1]
	srcPath := src[srcColonIdx+1:]
	dstRemote := dst[:dstColonIdx+1]
	dstPath := dst[dstColonIdx+1:]
	backupRemote := backupDir[:backupColonIdx+1]
	backupPath := backupDir[backupColonIdx+1:]

	fmt.Printf("[Rclone-Go] Parsed: srcRemote=%s, srcPath=%s, dstRemote=%s, dstPath=%s\n", srcRemote, srcPath, dstRemote, dstPath)

	// Get filesystems
	srcFs, err := getFs(ctx, srcRemote)
	if err != nil {
		return fmt.Errorf("failed to create source filesystem: %w", err)
	}

	dstFs, err := getFs(ctx, dstRemote)
	if err != nil {
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	backupFs, err := getFs(ctx, backupRemote)
	if err != nil {
		return fmt.Errorf("failed to create backup filesystem: %w", err)
	}

	// Check if destination file exists
	dstObj, dstErr := dstFs.NewObject(ctx, dstPath)
	if dstErr == nil {
		// Destination exists - back it up first
		fmt.Printf("[Rclone-Go] Destination exists, creating backup...\n")

		// Create backup directory
		err = operations.Mkdir(ctx, backupFs, backupPath)
		if err != nil && err != fs.ErrorDirExists {
			return fmt.Errorf("failed to create backup directory: %w", err)
		}

		// Extract filename and create backup path
		fileName := dstPath
		if lastSlash := strings.LastIndex(dstPath, "/"); lastSlash >= 0 {
			fileName = dstPath[lastSlash+1:]
		}
		backupFilePath := backupPath + "/" + fileName

		// Copy existing file to backup
		_, err = operations.Copy(ctx, backupFs, nil, backupFilePath, dstObj)
		if err != nil {
			return fmt.Errorf("failed to backup existing file: %w", err)
		}
		fmt.Printf("[Rclone-Go] ✅ Created backup at: %s\n", backupFilePath)
	}

	// Get source object
	srcObj, err := srcFs.NewObject(ctx, srcPath)
	if err != nil {
		return fmt.Errorf("failed to get source object: %w", err)
	}

	// Copy source to destination
	_, err = operations.Copy(ctx, dstFs, nil, dstPath, srcObj)
	if err != nil {
		return fmt.Errorf("failed to copy file: %w", err)
	}

	fmt.Printf("[Rclone-Go] ✅ CopyWithBackup completed successfully\n")
	return nil
}

// CopyFile copies a single file from source to destination
// src: source path (e.g., "remote:path/to/source.txt")
// dst: destination directory path (e.g., "remote:path/to/dest/") - file will be copied into this directory
// Returns: error if any
func CopyFile(src string, dst string) error {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] CopyFile called: src=%s, dst=%s\n", src, dst)

	// Parse remote:path format manually to preserve the FULL paths
	// fspath.Split incorrectly splits off the last component as a "filename"
	srcColonIdx := strings.Index(src, ":")
	dstColonIdx := strings.Index(dst, ":")

	if srcColonIdx < 0 || dstColonIdx < 0 {
		return fmt.Errorf("invalid path format - missing colon")
	}

	srcRemote := src[:srcColonIdx+1]
	srcPath := src[srcColonIdx+1:]
	dstRemote := dst[:dstColonIdx+1]
	dstPath := dst[dstColonIdx+1:]

	fmt.Printf("[Rclone-Go] Parsed: srcRemote=%s, srcPath=%s, dstRemote=%s, dstPath=%s\n", srcRemote, srcPath, dstRemote, dstPath)

	// Get filesystems
	srcFs, err := getFs(ctx, srcRemote)
	if err != nil {
		return fmt.Errorf("failed to create source filesystem: %w", err)
	}

	dstFs, err := getFs(ctx, dstRemote)
	if err != nil {
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	// Get source object
	srcObj, err := srcFs.NewObject(ctx, srcPath)
	if err != nil {
		return fmt.Errorf("failed to get source object: %w", err)
	}

	// Create destination directory if needed
	err = operations.Mkdir(ctx, dstFs, dstPath)
	if err != nil && err != fs.ErrorDirExists {
		fmt.Printf("[Rclone-Go] Warning: failed to create destination directory: %v\n", err)
	}

	// Extract filename and create full destination path
	fileName := srcPath
	if lastSlash := strings.LastIndex(srcPath, "/"); lastSlash >= 0 {
		fileName = srcPath[lastSlash+1:]
	}
	fullDstPath := strings.TrimSuffix(dstPath, "/") + "/" + fileName

	// Copy source to destination
	_, err = operations.Copy(ctx, dstFs, nil, fullDstPath, srcObj)
	if err != nil {
		return fmt.Errorf("failed to copy file: %w", err)
	}

	fmt.Printf("[Rclone-Go] ✅ CopyFile completed successfully to: %s\n", fullDstPath)
	return nil
}

// CopyFileWithBackup copies a file with optional versioning backup
// If backupDir is non-empty and the destination file exists, it will be backed up first
// src: source path (e.g., "remote:path/to/source.txt")
// dst: destination path (e.g., "remote:path/to/dest.txt") - the exact destination file path
// backupDir: backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
// Returns: error if any
//
//export CopyFileWithBackup
func CopyFileWithBackup(src string, dst string, backupDir string) error {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] CopyFileWithBackup called: src=%s, dst=%s, backupDir=%s\n", src, dst, backupDir)

	// If no backup dir is provided, just use the regular CopyTo
	if backupDir == "" {
		return CopyTo(src, dst)
	}

	// Parse destination path
	dstColonIdx := strings.Index(dst, ":")
	if dstColonIdx < 0 {
		return fmt.Errorf("invalid destination path format: %s", dst)
	}
	dstRemote := dst[:dstColonIdx+1]
	dstPath := dst[dstColonIdx+1:]

	// Get destination filesystem
	dstFs, err := getFs(ctx, dstRemote)
	if err != nil {
		return fmt.Errorf("failed to create destination filesystem: %w", err)
	}

	// Check if destination file already exists
	dstObj, dstErr := dstFs.NewObject(ctx, dstPath)
	if dstErr == nil {
		// Destination file exists - back it up before the copy
		fmt.Printf("[Rclone-Go] 🔒 Destination exists, creating versioning backup...\n")

		// Parse backup dir path
		backupColonIdx := strings.Index(backupDir, ":")
		if backupColonIdx < 0 {
			return fmt.Errorf("invalid backup dir format: %s", backupDir)
		}
		backupRemote := backupDir[:backupColonIdx+1]
		backupPath := backupDir[backupColonIdx+1:]

		backupFs, err := getFs(ctx, backupRemote)
		if err != nil {
			fmt.Printf("[Rclone-Go] ⚠️ Failed to create backup filesystem (continuing with copy): %v\n", err)
		} else {
			// Calculate relative path from top-level folder
			pathParts := strings.Split(dstPath, "/")
			var relativePath string
			if len(pathParts) > 1 {
				relativePath = strings.Join(pathParts[1:], "/")
			} else {
				relativePath = dstPath
				if lastSlash := strings.LastIndex(relativePath, "/"); lastSlash >= 0 {
					relativePath = relativePath[lastSlash+1:]
				}
			}

			backupFilePath := backupPath + "/" + relativePath
			fmt.Printf("[Rclone-Go] 🔒 Backup path: %s\n", backupFilePath)

			// Create backup directory structure
			backupFileDir := backupFilePath
			if lastSlash := strings.LastIndex(backupFilePath, "/"); lastSlash >= 0 {
				backupFileDir = backupFilePath[:lastSlash]
			}
			operations.Mkdir(ctx, backupFs, backupFileDir)

			// Copy destination file to backup location
			_, copyErr := operations.Copy(ctx, backupFs, nil, backupFilePath, dstObj)
			if copyErr != nil {
				fmt.Printf("[Rclone-Go] ⚠️ Failed to create backup (continuing with copy): %v\n", copyErr)
			} else {
				fmt.Printf("[Rclone-Go] ✅ Created versioning backup at: %s\n", backupFilePath)
			}
		}
	} else {
		fmt.Printf("[Rclone-Go] Destination doesn't exist, no backup needed\n")
	}

	// Now perform the copy
	return CopyTo(src, dst)
}

// CopyTo copies a single file to a specific destination path (like rclone copyto)
// Unlike CopyFile which copies to a directory, this copies to an exact destination path
// src: source path (e.g., "remote:path/to/source.txt" or "/local/path/file.txt")
// dst: destination path (e.g., "remote:path/to/dest.txt" or "/local/path/newfile.txt")
// Returns: error if any
//
//export CopyTo
func CopyTo(src string, dst string) error {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] CopyTo called: src=%s, dst=%s\n", src, dst)

	// Handle local paths (no colon prefix)
	srcIsLocal := !strings.Contains(src, ":")
	dstIsLocal := !strings.Contains(dst, ":")

	var srcFs, dstFs fs.Fs
	var srcPath, dstPath string
	var err error

	if srcIsLocal {
		// Local source - use the local filesystem
		srcDir := filepath.Dir(src)
		srcPath = filepath.Base(src)
		srcFs, err = getFs(ctx, srcDir)
		if err != nil {
			return fmt.Errorf("failed to create source filesystem: %w", err)
		}
	} else {
		// Remote source
		srcColonIdx := strings.Index(src, ":")
		srcRemote := src[:srcColonIdx+1]
		srcPath = src[srcColonIdx+1:]
		srcFs, err = getFs(ctx, srcRemote)
		if err != nil {
			return fmt.Errorf("failed to create source filesystem: %w", err)
		}
	}

	if dstIsLocal {
		// Local destination - use the local filesystem
		dstDir := filepath.Dir(dst)
		dstPath = filepath.Base(dst)
		// Create destination directory if needed
		if err := os.MkdirAll(dstDir, 0755); err != nil {
			return fmt.Errorf("failed to create destination directory: %w", err)
		}
		dstFs, err = getFs(ctx, dstDir)
		if err != nil {
			return fmt.Errorf("failed to create destination filesystem: %w", err)
		}
	} else {
		// Remote destination
		dstColonIdx := strings.Index(dst, ":")
		dstRemote := dst[:dstColonIdx+1]
		dstPath = dst[dstColonIdx+1:]
		dstFs, err = getFs(ctx, dstRemote)
		if err != nil {
			return fmt.Errorf("failed to create destination filesystem: %w", err)
		}
	}

	// Get source object
	srcObj, err := srcFs.NewObject(ctx, srcPath)
	if err != nil {
		return fmt.Errorf("failed to get source object: %w", err)
	}

	// Create destination parent directory if needed (for remote destinations)
	if !dstIsLocal {
		parentDir := filepath.Dir(dstPath)
		if parentDir != "" && parentDir != "." {
			err = operations.Mkdir(ctx, dstFs, parentDir)
			if err != nil && err != fs.ErrorDirExists {
				fmt.Printf("[Rclone-Go] Warning: failed to create destination directory: %v\n", err)
			}
		}
	}

	// Copy source to destination with the exact destination path
	_, err = operations.Copy(ctx, dstFs, nil, dstPath, srcObj)
	if err != nil {
		return fmt.Errorf("failed to copy file: %w", err)
	}

	fmt.Printf("[Rclone-Go] ✅ CopyTo completed successfully: %s -> %s\n", src, dst)
	return nil
}

// RestoreVersion restores a file from a backup location to its original location
// backupPath: full path to the backup file (e.g., "remote:folder/.versioning/2024-01-15/file.txt")
// originalPath: where to restore the file (e.g., "remote:folder/file.txt")
// safetyBackupDir: where to backup current file before restore (e.g., "remote:folder/.restore-safety/2024-01-15")
// Returns: error if any
func RestoreVersion(backupPath string, originalPath string, safetyBackupDir string) error {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] RestoreVersion called: backup=%s, original=%s, safety=%s\n",
		backupPath, originalPath, safetyBackupDir)

	// Parse remote:path format manually to preserve the FULL paths
	// fspath.Split incorrectly splits off the last component as a "filename"
	backupColonIdx := strings.Index(backupPath, ":")
	origColonIdx := strings.Index(originalPath, ":")
	safetyColonIdx := strings.Index(safetyBackupDir, ":")

	if backupColonIdx < 0 || origColonIdx < 0 || safetyColonIdx < 0 {
		return fmt.Errorf("invalid path format - missing colon")
	}

	backupRemote := backupPath[:backupColonIdx+1]
	backupFilePath := backupPath[backupColonIdx+1:]
	origRemote := originalPath[:origColonIdx+1]
	origFilePath := originalPath[origColonIdx+1:]
	safetyRemote := safetyBackupDir[:safetyColonIdx+1]
	safetyDirPath := safetyBackupDir[safetyColonIdx+1:]

	fmt.Printf("[Rclone-Go] Parsed: backupRemote=%s, backupFilePath=%s, origFilePath=%s\n", backupRemote, backupFilePath, origFilePath)

	// Get filesystems
	backupFs, err := getFs(ctx, backupRemote)
	if err != nil {
		return fmt.Errorf("failed to create backup filesystem: %w", err)
	}

	origFs, err := getFs(ctx, origRemote)
	if err != nil {
		return fmt.Errorf("failed to create original filesystem: %w", err)
	}

	safetyFs, err := getFs(ctx, safetyRemote)
	if err != nil {
		return fmt.Errorf("failed to create safety backup filesystem: %w", err)
	}

	// Check if original file exists - if so, create safety backup
	origObj, origErr := origFs.NewObject(ctx, origFilePath)
	if origErr == nil {
		fmt.Printf("[Rclone-Go] Original exists, creating safety backup...\n")

		// Extract the relative path within the top-level folder
		// origFilePath is like "lestone/Documents/file.txt"
		// safetyDirPath is like "lestone/.lestone-versioning/2024-01-15"
		// We want to create "lestone/.lestone-versioning/2024-01-15/Documents/file.txt"
		//
		// First, find the top-level folder from origFilePath
		origPathParts := strings.Split(origFilePath, "/")
		var relativePath string
		if len(origPathParts) > 1 {
			// Get everything after the top-level folder
			// "lestone/Documents/file.txt" -> "Documents/file.txt"
			relativePath = strings.Join(origPathParts[1:], "/")
		} else {
			// Just the filename if it's at the root of the top-level folder
			relativePath = origFilePath
			if lastSlash := strings.LastIndex(relativePath, "/"); lastSlash >= 0 {
				relativePath = relativePath[lastSlash+1:]
			}
		}

		safetyFilePath := safetyDirPath + "/" + relativePath
		fmt.Printf("[Rclone-Go] Backup path: %s (relativePath=%s)\n", safetyFilePath, relativePath)

		// Create safety backup parent directory (need to create subdirs too)
		safetyFileDir := safetyFilePath
		if lastSlash := strings.LastIndex(safetyFilePath, "/"); lastSlash >= 0 {
			safetyFileDir = safetyFilePath[:lastSlash]
		}
		err = operations.Mkdir(ctx, safetyFs, safetyFileDir)
		if err != nil && err != fs.ErrorDirExists {
			return fmt.Errorf("failed to create safety backup directory: %w", err)
		}

		// Copy current file to safety backup
		_, err = operations.Copy(ctx, safetyFs, nil, safetyFilePath, origObj)
		if err != nil {
			return fmt.Errorf("failed to create safety backup: %w", err)
		}
		fmt.Printf("[Rclone-Go] ✅ Created safety backup at: %s\n", safetyFilePath)

		// Delete the original before restoring
		err = operations.DeleteFile(ctx, origObj)
		if err != nil {
			fmt.Printf("[Rclone-Go] ⚠️ Failed to delete original, will try overwrite: %v\n", err)
		}
	}

	// Get the backup object
	backupObj, err := backupFs.NewObject(ctx, backupFilePath)
	if err != nil {
		return fmt.Errorf("failed to get backup object: %w", err)
	}

	// Copy backup to original location
	_, err = operations.Copy(ctx, origFs, nil, origFilePath, backupObj)
	if err != nil {
		return fmt.Errorf("failed to restore file: %w", err)
	}

	fmt.Printf("[Rclone-Go] ✅ RestoreVersion completed successfully\n")
	return nil
}

// ListBackupContents lists all files in a backup snapshot directory (recursive)
// snapshotPath: path to the snapshot (e.g., "remote:folder/.versioning/2024-01-15")
// Returns: JSON array of file info [{path, size, modTime, isDir}]
//
// `path` is relative to the snapshot root and RETAINS its directory
// components — a file at "…/2024-01-15/Documents/reports/q3.pdf" is reported
// as "Documents/reports/q3.pdf", not "q3.pdf". Callers use it as a key to pair
// backed-up files with their live counterparts, so a flattened basename would
// silently collide every same-named file across the tree.
func ListBackupContents(snapshotPath string) (string, error) {
	items, _, err := listBackupContentsInternal(snapshotPath, 0, 0)
	return items, err
}

// ListBackupContentsChecked is ListBackupContents plus the two things a backup
// MANIFEST needs and a bare JSON array cannot express:
//
//   - An explicit completeness flag. The walk logs and skips a subdirectory it
//     cannot list, which leaves a short listing indistinguishable from a
//     genuinely small snapshot. Code that treats a manifest as a record of what
//     existed must never read that absence as proof of deletion, so it has to
//     be told.
//   - A cap on entries. A caller that turns the listing into a resident data
//     structure needs it bounded; hitting the cap stops the walk there and
//     reports complete=false, rather than assembling the whole tree in memory
//     first and discarding the tail afterwards.
//
// maxEntries <= 0 means unlimited.
//
// Returns: {"complete":bool,"items":[…same objects as ListBackupContents…]}
// ListBackupContentsChecked lists a tree recursively. timeoutSeconds > 0 bounds
// the walk: whatever was listed by the deadline comes back with complete=false
// rather than as an error, so a slow destination yields a partial tree instead
// of a run that never ends. The Backup/Home live-tree enumeration on an sftp
// NAS held a run open for 48 minutes and was still going when the reaper
// killed it -- and, being uncancellable, kept going afterwards.
func ListBackupContentsChecked(snapshotPath string, maxEntries int, timeoutSeconds int) (string, error) {
	items, complete, err := listBackupContentsInternal(snapshotPath, maxEntries, timeoutSeconds)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf(`{"complete":%t,"items":%s}`, complete, items), nil
}

// listBackupContentsInternal is the shared walk. It returns the JSON array of
// entries and whether the whole tree beneath the snapshot was covered.
func listBackupContentsInternal(snapshotPath string, maxEntries int, timeoutSeconds int) (string, bool, error) {
	ctx := context.Background()
	if timeoutSeconds > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, time.Duration(timeoutSeconds)*time.Second)
		defer cancel()
	}
	// SlowModTime backends (S3 and friends) answer ModTime() with a HEAD per
	// object unless told to use the server's own timestamp; a 147k-file tree
	// is 147k HEADs. The live tree records when the destination last wrote
	// the object, which is exactly the server timestamp.
	ctx, ci := fs.AddConfig(ctx)
	ci.UseServerModTime = true

	fmt.Printf("[Rclone-Go] ListBackupContents called: %s\n", snapshotPath)

	// Parse remote:path format manually to preserve the FULL path
	// fspath.Split incorrectly splits off the last component as a "filename"
	colonIdx := strings.Index(snapshotPath, ":")
	if colonIdx < 0 {
		return "", false, fmt.Errorf("invalid snapshot path format: %s", snapshotPath)
	}
	remoteName := snapshotPath[:colonIdx+1] // e.g., "B2:"
	dirPath := snapshotPath[colonIdx+1:]    // e.g., "lestone/.lestone-versioning/2026-01-18_17-34-22"

	fmt.Printf("[Rclone-Go] Parsed: remoteName=%s, dirPath=%s\n", remoteName, dirPath)

	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return "", false, fmt.Errorf("failed to create filesystem: %w", err)
	}

	// A hash is free when the backend hands it back with the listing (S3,
	// B2, Drive...). On a SlowHash backend it is a full read of the file:
	// sftp runs `md5sum` on the server, local reads the file. Asking for it
	// here hashed every file of every live tree on every run -- the entire
	// backup, over SSH, per enumeration. Verification drills already cope
	// with a missing hash by comparing sizes.
	hashType := hash.None
	if !fsInfo.Features().SlowHash {
		hashType = fsInfo.Hashes().GetOne()
	}

	// Use strings.Builder for output
	var builder strings.Builder
	builder.WriteString("[")
	firstItem := true

	// Goes false the moment any part of the tree is skipped — an unlistable
	// subdirectory, or the entry cap.
	complete := true
	emitted := 0

	// Recursive listing function.
	//
	// `relativeBase` is the reported path of `basePath` relative to the
	// snapshot root, and it is ACCUMULATED down the recursion rather than
	// recovered afterwards by stripping a prefix off entry.Remote(). Two
	// reasons that matters:
	//
	//   - `dirPath` is passed to List verbatim, and for a local-type remote it
	//     is an absolute path while entry.Remote() is root-relative. A literal
	//     prefix comparison between the two silently fails to match and leaks
	//     the full path into the result.
	//   - The obvious shortcut — path.Base(entry.Remote()) — discards the
	//     directory components entirely, so every nested file reports as a
	//     bare filename and same-named files across the tree collide.
	//
	// Accumulating sidesteps both: path.Base is used only for the ONE leaf
	// component it is correct for, and the parent chain comes from the caller.
	var listRecursive func(basePath string, relativeBase string) error
	listRecursive = func(basePath string, relativeBase string) error {
		if ctx.Err() != nil || (maxEntries > 0 && emitted >= maxEntries) {
			complete = false
			return nil
		}

		entries, err := fsInfo.List(ctx, basePath)
		if err != nil {
			if ctx.Err() != nil {
				// Deadline hit mid-listing: keep what we have.
				complete = false
				return nil
			}
			return err
		}

		for _, entry := range entries {
			if ctx.Err() != nil || (maxEntries > 0 && emitted >= maxEntries) {
				complete = false
				return nil
			}

			// Entries of List(basePath) are its direct children, so the last
			// component of entry.Remote() is this entry's name within it.
			name := path.Base(entry.Remote())
			relativePath := name
			if relativeBase != "" {
				relativePath = relativeBase + "/" + name
			}

			isDir := false
			fileHash := ""
			hashKind := ""
			size := int64(0)
			modTime := ""

			if obj, ok := entry.(fs.Object); ok {
				size = obj.Size()
				modTime = obj.ModTime(ctx).Format(time.RFC3339)
				// CHECKSUM, WHEN THE BACKEND ALREADY HAS ONE.
				//
				// Restore drills could only ever compare SIZE, because nothing ever
				// recorded a hash: BackupManifest.Entry is built without one at both
				// construction sites, and this listing had no field to carry it.
				// Real reports were 25-of-25 "size only" on every clean sync, which
				// catches a truncated file and misses a single flipped byte.
				//
				// The rule is COST. Hash() is free on a backend that returns the
				// checksum in its listing -- S3, B2 and pCloud all do, and the object
				// is already in hand. It is NOT free on one that must read the file
				// back to compute it, which would turn every backup into a full
				// re-read of the destination. Asking only for the backend's declared
				// listing hash keeps that boundary: an empty answer leaves today's
				// behaviour untouched, one file at a time.
				if hashType != hash.None {
					if h, herr := obj.Hash(ctx, hashType); herr == nil && h != "" {
						fileHash = h
						hashKind = hashType.String()
					}
				}
			} else if dir, ok := entry.(fs.Directory); ok {
				isDir = true
				// Recurse into subdirectory. A subdirectory we cannot list is
				// skipped rather than failing the whole snapshot, but the gap
				// is recorded so callers that need it can be told.
				if err := listRecursive(dir.Remote(), relativePath); err != nil {
					fmt.Printf("[Rclone-Go] ⚠️ Error listing subdirectory %s: %v\n", dir.Remote(), err)
					complete = false
				}
				dirModTime := dir.ModTime(ctx)
				if !dirModTime.IsZero() {
					modTime = dirModTime.Format(time.RFC3339)
				}
			}

			if !firstItem {
				builder.WriteString(",")
			}
			firstItem = false

			// Escape for JSON (backslashes, quotes, control characters). A
			// single unescaped backslash in a filename makes the whole JSON
			// document unparseable, which loses the entire listing rather than
			// one file.
			escapedPath := jsonEscape(relativePath)
			fmt.Fprintf(&builder, `{"path":"%s","size":%d,"modTime":"%s","isDir":%t,"hash":"%s","hashKind":"%s"}`,
				escapedPath, size, modTime, isDir, fileHash, hashKind)
			emitted++
		}

		return nil
	}

	if err := listRecursive(dirPath, ""); err != nil {
		return "", false, fmt.Errorf("failed to list backup contents: %w", err)
	}

	builder.WriteString("]")

	result := builder.String()
	fmt.Printf("[Rclone-Go] ✅ Listed backup contents: %d chars, %d entries (complete=%t)\n",
		len(result), emitted, complete)
	return result, complete, nil
}

// GetFileInfo gets metadata for a single file
// remotePath: full path to the file (e.g., "remote:path/to/file.txt")
// Returns: JSON object {name, size, modTime, exists}
func GetFileInfo(remotePath string) (string, error) {
	ctx := context.Background()

	fmt.Printf("[Rclone-Go] GetFileInfo called: %s\n", remotePath)

	// Parse remote:path format manually to preserve the FULL path
	// fspath.Split incorrectly splits off the last component as a "filename"
	colonIdx := strings.Index(remotePath, ":")
	if colonIdx < 0 {
		return "", fmt.Errorf("invalid remote path format: %s", remotePath)
	}
	remoteName := remotePath[:colonIdx+1] // e.g., "B2:"
	filePath := remotePath[colonIdx+1:]   // e.g., "lestone/Documents/file.txt"

	fmt.Printf("[Rclone-Go] Parsed: remoteName=%s, filePath=%s\n", remoteName, filePath)

	fsInfo, err := getFs(ctx, remoteName)
	if err != nil {
		return "", fmt.Errorf("failed to create filesystem: %w", err)
	}

	// Try to get the object
	obj, err := fsInfo.NewObject(ctx, filePath)
	if err != nil {
		// File doesn't exist
		fmt.Printf("[Rclone-Go] File not found: %s\n", remotePath)
		return `{"exists":false}`, nil
	}

	name := obj.Remote()
	size := obj.Size()
	modTime := obj.ModTime(ctx).Format(time.RFC3339)

	// Extract just the filename
	if lastSlash := strings.LastIndex(name, "/"); lastSlash >= 0 {
		name = name[lastSlash+1:]
	}

	result := fmt.Sprintf(`{"exists":true,"name":"%s","size":%d,"modTime":"%s"}`,
		jsonEscape(name), size, modTime)

	fmt.Printf("[Rclone-Go] ✅ File info: %s\n", result)
	return result, nil
}
