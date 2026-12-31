// Package daemon is the long-running process: it embeds rclone, keeps
// mounts up, runs scheduled syncs, watches for drives, serves the local UI
// and API, and shows the tray icon.
package daemon

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/blaineam/enter-space/go/internal/android"
	"github.com/blaineam/enter-space/go/internal/backup"
	"github.com/blaineam/enter-space/go/internal/cloudfiles"
	"github.com/blaineam/enter-space/go/internal/desktop"
	"github.com/blaineam/enter-space/go/internal/jobs"
	"github.com/blaineam/enter-space/go/internal/license"
	"github.com/blaineam/enter-space/go/internal/lock"
	"github.com/blaineam/enter-space/go/internal/mounts"
	"github.com/blaineam/enter-space/go/internal/packs"
	"github.com/blaineam/enter-space/go/internal/paths"
	"github.com/blaineam/enter-space/go/internal/rcl"
	"github.com/blaineam/enter-space/go/internal/secrets"
	"github.com/blaineam/enter-space/go/internal/settings"
	"github.com/blaineam/enter-space/go/internal/tray"
	"github.com/blaineam/enter-space/go/internal/version"
	"github.com/blaineam/enter-space/go/internal/volumes"
	"github.com/rclone/rclone/fs"
)

// ErrAlreadyRunning is returned by Run when another daemon holds the lock.
var ErrAlreadyRunning = lock.ErrHeld

// Options for Run.
type Options struct {
	Tray   bool // show the tray icon (desktop sessions)
	OpenUI bool // open the UI window once started
}

// Handshake is api.json: how clients reach the daemon.
type Handshake struct {
	URL     string `json:"url"`
	Token   string `json:"token"`
	PID     int    `json:"pid"`
	Version string `json:"version"`
}

// Daemon is the running process.
type Daemon struct {
	store     *settings.Store
	mounts    *mounts.Manager
	runner    *jobs.Runner
	sched     *jobs.Scheduler
	vols      *volumes.Watcher
	engine    *backup.Engine
	portal    portal
	rc        rcl.Caller
	hub       *hub
	lic       *license.Manager
	lastRunFn func(id string) time.Time // tests

	plansMu    sync.Mutex
	plansCache []license.Plan
	opened     atomic.Bool  // a checkout page was opened: licenceRefresher asks about it
	uiClaimed  atomic.Int64 // when the window last asked for a purchase (Unix seconds)
	plansAt    time.Time
	insp       packs.Inspector
	dop        packs.Doppel
	libs       libraries

	token   string // bearer for the CLI
	session string // cookie for the UI window
	host    string // 127.0.0.1:port

	codesMu sync.Mutex
	codes   map[string]time.Time

	notice   atomic.Value // string shown as a banner
	failures atomic.Int64 // unseen sync failures (tray badge)

	quitOnce sync.Once
	quitCh   chan struct{}
	stop     func()
}

func randHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

func logf(format string, args ...any) { fs.Logf(nil, "esl: "+format, args...) }

// openSettings loads settings.json; an unreadable file is moved aside so
// the app still starts (it runs unattended at login) and the UI says so.
func openSettings() (*settings.Store, string, error) {
	st, err := settings.Open(paths.SettingsFile())
	if err == nil {
		return st, "", nil
	}
	aside := paths.SettingsFile() + ".broken-" + time.Now().Format("20060102-150405")
	if rerr := os.Rename(paths.SettingsFile(), aside); rerr != nil {
		return nil, "", fmt.Errorf("%w (and it could not be moved aside: %v)", err, rerr)
	}
	st, err2 := settings.Open(paths.SettingsFile())
	if err2 != nil {
		return nil, "", err2
	}
	return st, fmt.Sprintf("Your settings file could not be read (%v). It was moved to %s and Enter Space started fresh.", err, aside), nil
}

func cloudConfig(logf func(string, ...any), changed func()) cloudfiles.Config {
	return cloudfiles.Config{
		StateDir: filepath.Join(paths.StateDir(), "drives"),
		RootDir:  filepath.Join(paths.StateDir(), "drive-files"),
		Version:  version.Version,
		// A sandbox leaves Explorer alone unless a test asks for it.
		Explorer: !paths.Sandboxed() || os.Getenv("ESL_E2E_SHELL") == "1",
		Logf:     logf,
		Notify:   desktop.Notify,
		Changed:  changed,
	}
}

// RemoveDriveFolders takes away every built-in Windows drive's folder. Only
// call it while holding the daemon's lock.
func RemoveDriveFolders() (kept []string, err error) {
	cloudfiles.Register(cloudConfig(func(string, ...any) {}, nil))
	return cloudfiles.RemoveAll()
}

// Run starts the daemon and blocks until it is told to quit.
func Run(o Options) error {
	d, err := Start(o)
	if err != nil {
		return err
	}
	if o.Tray && desktop.HasDesktop() {
		changes, unsub := d.hub.subscribe()
		// Blocks on this (main) thread until Quit.
		tray.Run(d.trayModel, changes, tray.Actions{
			Open:     d.OpenUI,
			OpenPath: func(p string) { _ = desktop.OpenFolder(p) },
			Mount:    func(id string, want bool) { _ = d.mounts.SetWant(id, want) },
			RunJob:   func(id string) { _ = d.runner.Start(id, "manual", "") },
			StopJob:  func(id string) { d.runner.Stop(id) },
			Seen:     func() { d.failures.Store(0); d.hub.notify() },
			Quit:     d.Quit,
		}, d.quitCh)
		unsub()
	}
	d.Wait()
	return nil
}

// Start brings the daemon up and returns once it is serving. Call Wait to
// block until Quit and shut down. The Android app uses these directly; the
// desktop uses Run.
func Start(o Options) (_ *Daemon, err error) {
	if err := paths.EnsureAll(); err != nil {
		return nil, err
	}
	lk, err := lock.Acquire(paths.LockFile())
	if err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			lk.Release()
		}
	}()

	store, notice, err := openSettings()
	if err != nil {
		return nil, err
	}
	prefs := store.Get().Prefs
	level := prefs.LogLevel
	if level == "" {
		level = "NOTICE"
	}
	if err := rcl.Init(rcl.Options{ConfigPath: paths.RcloneConfig(), CacheDir: paths.CacheDir(), LogFile: paths.LogFile(), LogLevel: level}); err != nil {
		return nil, err
	}
	logf("Enter Space %s starting (rclone %s, %s/%s), config %s", version.Version, rcl.Version(), runtime.GOOS, runtime.GOARCH, rcl.ConfigPath())

	if rcl.ConfigEncrypted() {
		if pw := secrets.ConfigPassword(); pw != "" {
			if err := rcl.Unlock(pw); err != nil {
				logf("saved rclone.conf password no longer works: %v", err)
			} else {
				logf("rclone.conf unlocked from the system keychain")
			}
		}
	}

	d := &Daemon{
		store:   store,
		rc:      rcl.Local{},
		hub:     newHub(400 * time.Millisecond),
		lic:     license.New(paths.StateDir(), licenseKeys()),
		token:   randHex(32),
		session: randHex(32),
		codes:   map[string]time.Time{},
		quitCh:  make(chan struct{}),
	}
	d.notice.Store(notice)
	if notice != "" {
		logf("%s", notice)
	}

	cloudfiles.Register(cloudConfig(logf, d.hub.notify))

	d.keepExisting()
	d.reconcileTier()
	d.mounts = mounts.New(mounts.Config{
		RC: d.rc, Store: store, Platform: mounts.OSPlatform{}, GOOS: runtime.GOOS,
		CacheDir: paths.CacheDir(), Resolve: rcl.Backend, Locked: rcl.ConfigLocked,
		Logf: logf, OnChange: d.hub.notify,
		Hide: d.hideMount,
	})
	d.portal = portal{indexes: map[string]portalIndex{}, alerted: map[string]string{}}
	d.engine = d.newEngine()
	d.runner = jobs.New(jobs.Config{
		RC: d.rc, Store: store, Resolve: rcl.Backend, BookPath: paths.HistoryFile(), Backup: d.engine,
		Workdir: paths.BisyncDir(), Logf: logf, OnChange: d.hub.notify, Locked: rcl.ConfigLocked,
		Allow: d.jobAllowed,
		OnFailure: func(j settings.Job, msg string) {
			d.failures.Add(1)
			desktop.Notify("Sync failed: "+j.Name, msg)
		},
	})
	d.sched = &jobs.Scheduler{Runner: d.runner, Store: store, Logf: logf, Now: android.Now, StartDelay: 45 * time.Second, VolumeCooldown: 10 * time.Minute}
	d.vols = volumes.NewWatcher(nil, 3*time.Second)
	d.sched.Hold = d.hold
	d.applyPrefs()

	ctx, cancel := context.WithCancel(context.Background())

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		cancel()
		return nil, err
	}
	d.host = ln.Addr().String()
	srv := &http.Server{Handler: d.routes(), ReadHeaderTimeout: 10 * time.Second}
	go func() {
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logf("api server: %v", err)
		}
	}()
	if err := settings.WriteJSONAtomic(paths.APIFile(), Handshake{URL: "http://" + d.host, Token: d.token, PID: os.Getpid(), Version: version.Version}); err != nil {
		cancel()
		_ = srv.Close()
		return nil, fmt.Errorf("writing %s: %w", paths.APIFile(), err)
	}

	d.mounts.Start(ctx)
	go d.licenceRefresher(ctx, logf)
	go d.sched.Run(ctx, 15*time.Second)
	go d.vols.Run(ctx, func(v volumes.Volume) {
		d.hub.notify()
		d.sched.VolumeArrived(v)
	}, func(v volumes.Volume) {
		d.sched.VolumeRemoved(v)
		d.hub.notify()
	})

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	go func() {
		select {
		case <-sig:
			logf("signal received, shutting down")
			d.Quit()
		case <-d.quitCh:
		}
	}()

	d.firstRun()
	if o.OpenUI {
		d.OpenUI()
	}

	d.stop = func() {
		logf("stopping syncs and unmounting")
		cancel()
		d.runner.StopAll(10 * time.Second)
		d.insp.Stop()
		d.dop.Stop()
		d.libs.stopAll()
		d.mounts.Shutdown(20 * time.Second)
		sctx, scancel := context.WithTimeout(context.Background(), 2*time.Second)
		_ = srv.Shutdown(sctx)
		scancel()
		_ = os.Remove(paths.APIFile())
		lk.Release()
		logf("stopped")
	}
	return d, nil
}

// Wait blocks until Quit, then shuts everything down. Call it once.
func (d *Daemon) Wait() {
	<-d.quitCh
	d.stop()
}

// Quit asks the daemon to stop.
func (d *Daemon) Quit() {
	d.quitOnce.Do(func() {
		close(d.quitCh)
		tray.Quit()
	})
}

// firstRun turns on start-at-login the first time the app runs in a
// desktop session: that is what people expect from a drive-mapping tool.
// Turning it off in Settings is remembered (the marker stays).
func (d *Daemon) firstRun() {
	marker := filepath.Join(paths.StateDir(), "first-run-done")
	if _, err := os.Stat(marker); err == nil {
		return
	}
	if desktop.HasDesktop() && paths.Home() == "" {
		if err := desktop.SetAutostart(true, false); err != nil {
			logf("could not enable start at login: %v", err)
		}
	}
	_ = os.WriteFile(marker, []byte(time.Now().Format(time.RFC3339)+"\n"), 0o600)
}

// applyPrefs pushes preferences into the running rclone.
func (d *Daemon) applyPrefs() {
	p := d.store.Get().Prefs
	rate := p.BWLimit
	if rate == "" {
		rate = "off"
	}
	if _, err := d.rc.Call(context.Background(), "core/bwlimit", rcl.Params{"rate": rate}); err != nil {
		logf("bandwidth limit %q: %v", rate, err)
	}
	if p.LogLevel != "" {
		var lvl fs.LogLevel
		if lvl.Set(p.LogLevel) == nil {
			fs.GetConfig(context.Background()).LogLevel = lvl
		}
	}
}

// afterSettings runs after any settings change.
func (d *Daemon) afterSettings() {
	d.reconcileTier()
	doc := d.store.Get()
	keep := map[string]bool{}
	for _, j := range doc.Jobs {
		keep[j.ID] = true
	}
	d.runner.Forget(keep)
	d.applyPrefs()
	d.mounts.Kick()
	d.hub.notify()
}

// OpenUI opens the settings window with a fresh one-time login code.
func (d *Daemon) OpenUI() {
	url := fmt.Sprintf("http://%s/login?code=%s", d.host, d.newCode())
	if err := desktop.OpenURL(url); err != nil {
		logf("open UI: %v", err)
	}
}

func (d *Daemon) newCode() string {
	code := randHex(24)
	d.codesMu.Lock()
	defer d.codesMu.Unlock()
	now := time.Now()
	for c, exp := range d.codes {
		if now.After(exp) {
			delete(d.codes, c)
		}
	}
	d.codes[code] = now.Add(2 * time.Minute)
	return code
}

func (d *Daemon) useCode(code string) bool {
	d.codesMu.Lock()
	defer d.codesMu.Unlock()
	exp, ok := d.codes[code]
	delete(d.codes, code)
	return ok && time.Now().Before(exp)
}

// trayModel summarises state for the tray menu.
func (d *Daemon) trayModel() tray.Model {
	doc := d.store.Get()
	m := tray.Model{Locked: rcl.ConfigLocked()}
	states := map[string]mounts.State{}
	for _, s := range d.mounts.Snapshot() {
		states[s.ID] = s
	}
	up, trouble := 0, 0
	for _, mt := range doc.Mounts {
		s := states[mt.ID]
		item := tray.MountItem{ID: mt.ID, Name: mt.Name, Want: s.Want, Path: s.MountPoint}
		switch s.Status {
		case mounts.StatusMounted:
			item.Mounted = true
			up++
			if s.Error != "" {
				trouble++
				item.Problem = true
			}
		case mounts.StatusRetrying, mounts.StatusLocked:
			trouble++
			item.Problem = true
		}
		m.Mounts = append(m.Mounts, item)
	}
	running := 0
	for i, s := range d.runner.Snapshot() {
		j := doc.Jobs[i]
		item := tray.JobItem{ID: j.ID, Name: j.Name, Running: s.Running != nil, NeedsDrive: strings.Contains(j.Source+j.Dest, "{volume}")}
		if s.Running != nil {
			running++
		}
		if s.Last != nil && !s.Last.OK {
			item.Failed = true
		}
		m.Jobs = append(m.Jobs, item)
	}
	for _, a := range d.backupHealth(doc) {
		if a != nil && a.Critical {
			trouble++
		}
	}
	failed := d.failures.Load()
	m.Alert = trouble > 0 || failed > 0 || m.Locked
	switch {
	case m.Locked:
		m.Status = "rclone.conf is locked — open to unlock"
	case trouble > 0:
		m.Status = fmt.Sprintf("%d drive(s) need attention", trouble)
	case failed > 0:
		m.Status = fmt.Sprintf("%d sync(s) failed", failed)
	case running > 0:
		m.Status = fmt.Sprintf("Syncing (%d running)", running)
	case up > 0:
		m.Status = fmt.Sprintf("%d drive(s) connected", up)
	default:
		m.Status = "Ready"
	}
	m.FailedSeen = failed > 0
	return m
}
