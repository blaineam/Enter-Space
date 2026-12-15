//go:build windows && (amd64 || arm64)

package cloudfiles

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/rclone/rclone/cmd/mountlib"
	rfs "github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/lib/encoder"
	"github.com/rclone/rclone/vfs"
	"golang.org/x/sys/windows"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/cfapi"
	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

const providerName = "Enter Space Light"

// Timing.
const (
	settle       = 3 * time.Second // quiet time before a file is uploaded
	debounce     = time.Second
	retryFirst   = 5 * time.Second
	retryMax     = 2 * time.Minute
	fullPush     = 10 * time.Minute
	answerWithin = 50 * time.Second // Windows gives up after a minute
	confirmAfter = 10 * time.Second // before believing the server lost something
	deleteAfter  = 3 * time.Second  // for Windows to take a delete back
	// Small enough that a slow or limited connection still delivers each
	// piece well inside Windows' time limit.
	fetchChunk = 256 << 10
	fetchAlign = 4096
)

var (
	mu       sync.Mutex
	config   Config
	assigned = map[string]Options{} // mount point → drive settings
	drives   = map[string]*drive{}  // mount point → connected drive
	once     sync.Once
)

// Register makes this package rclone's "cloudfiles" mount type.
func Register(c Config) {
	mu.Lock()
	defer mu.Unlock()
	if c.Logf == nil {
		c.Logf = func(string, ...any) {}
	}
	if c.Changed == nil {
		c.Changed = func() {}
	}
	if c.Notify == nil {
		c.Notify = func(string, string) {}
	}
	config = c
	once.Do(func() {
		cfapi.ExposePlaceholders()
		mountlib.AddRc(MountType, mount)
	})
}

// Assign says which drive the next mount at mountPoint belongs to.
func Assign(mountPoint string, o Options) {
	mu.Lock()
	defer mu.Unlock()
	assigned[strings.ToUpper(mountPoint)] = o
}

// driveAt is the drive connected at mountPoint.
func driveAt(mountPoint string) (*drive, error) {
	mu.Lock()
	defer mu.Unlock()
	if d := drives[strings.ToUpper(mountPoint)]; d != nil {
		return d, nil
	}
	return nil, errors.New("connect the drive first")
}

// DeletedFiles lists what the drive at mountPoint has in its trash.
func DeletedFiles(ctx context.Context, mountPoint string) (DeletedList, error) {
	d, err := driveAt(mountPoint)
	if err != nil {
		return DeletedList{}, err
	}
	var l DeletedList
	l.Files, l.Total, l.Bytes, err = d.engine.DeletedFiles(ctx)
	return l, err
}

// RestoreDeleted puts a deleted file back and returns where.
func RestoreDeleted(ctx context.Context, mountPoint, id string) (string, error) {
	d, err := driveAt(mountPoint)
	if err != nil {
		return "", err
	}
	rel, err := d.engine.Restore(ctx, id)
	if err != nil {
		return "", err
	}
	// Look again at it and every folder above it.
	d.mu.Lock()
	for dir := parentDir(rel); ; dir = parentDir(dir) {
		d.pulls[dir] = true
		if dir == "" {
			break
		}
	}
	d.mu.Unlock()
	signal(d.pullNow)
	return rel, nil
}

// EmptyDeleted destroys everything in the drive's trash.
func EmptyDeleted(ctx context.Context, mountPoint string) (int, error) {
	d, err := driveAt(mountPoint)
	if err != nil {
		return 0, err
	}
	return d.engine.EmptyTrash(ctx)
}

// expireLoop removes what this drive deleted long enough ago.
func (d *drive) expireLoop(days int) {
	defer d.wg.Done()
	t := time.NewTimer(2 * time.Minute)
	defer t.Stop()
	for {
		select {
		case <-d.ctx.Done():
			return
		case <-t.C:
		}
		if n, err := d.engine.Expire(d.ctx, days); err != nil && d.ctx.Err() == nil {
			d.cfg.Logf("emptying old Deleted files: %v", err)
		} else if n > 0 {
			d.cfg.Logf("removed %d files deleted more than %d days ago", n, days)
		}
		t.Reset(12 * time.Hour)
	}
}

// DriveStatus describes the drive connected at mountPoint.
func DriveStatus(mountPoint string) (Status, bool) {
	mu.Lock()
	d := drives[strings.ToUpper(mountPoint)]
	mu.Unlock()
	if d == nil {
		return Status{}, false
	}
	s := d.engine.Status()
	return Status{Folder: d.folder.root, Pending: s.Pending, Errors: s.Errors, KeepsDeleted: d.keeps, CanKeep: d.canKeep}, true
}

// Supported explains why dir can't hold a drive, or returns nil.
func Supported(dir string) error {
	if err := cfapi.Available(); err != nil {
		return err
	}
	vol := filepath.VolumeName(dir)
	if len(vol) != 2 {
		return fmt.Errorf("%s must be on a local drive", dir)
	}
	if strings.EqualFold(strings.TrimRight(dir, `\`), vol) {
		return fmt.Errorf("a whole disk (%s) can't be a drive's folder; choose a folder", vol)
	}
	p, err := windows.UTF16PtrFromString(vol + `\`)
	if err != nil {
		return err
	}
	var name [32]uint16
	if err := windows.GetVolumeInformation(p, nil, 0, nil, nil, nil, &name[0], uint32(len(name))); err != nil {
		return fmt.Errorf("checking %s: %w", vol, err)
	}
	if t := windows.UTF16ToString(name[:]); t != "NTFS" {
		return fmt.Errorf("%s is formatted as %s; Windows only supports this kind of drive on NTFS", vol, t)
	}
	return nil
}

// longName expands short names like RUNNER~1 in a path that exists, and
// returns any other path unchanged.
func longName(p string) string {
	in, err := windows.UTF16PtrFromString(long(p))
	if err != nil {
		return p
	}
	buf := make([]uint16, 32768)
	n, err := windows.GetLongPathName(in, &buf[0], uint32(len(buf)))
	if err != nil || n == 0 || int(n) >= len(buf) {
		return p
	}
	return strings.TrimPrefix(windows.UTF16ToString(buf[:n]), `\\?\`)
}

func isLetter(s string) bool {
	s = strings.TrimSuffix(s, `\`)
	return len(s) == 2 && s[1] == ':'
}

// fetching is one download in progress.
type fetching struct {
	offset, length int64
	cancel         context.CancelFunc
}

type drive struct {
	folder *folder
	engine *engine.Engine
	conn   *cfapi.Connection
	cfg    Config
	// keeps and canKeep describe the drive's trash.
	keeps, canKeep bool
	ctx            context.Context
	cancel         context.CancelFunc
	wg             sync.WaitGroup

	mu      sync.Mutex
	dirty   map[string]bool
	all     bool
	pulls   map[string]bool
	fetches map[int64]map[int]fetching
	nextID  int
	kick    chan struct{}
	pullNow chan struct{}
}

func mount(v *vfs.VFS, mountPoint string, _ *mountlib.Options) (<-chan error, func() error, string, error) {
	mu.Lock()
	cfg := config
	opts := assigned[strings.ToUpper(mountPoint)]
	id, driveName := opts.ID, opts.Name
	mu.Unlock()
	if cfg.StateDir == "" {
		return nil, nil, "", errors.New("cloud drives aren't set up")
	}
	remoteFs := v.Fs()
	remote := rfs.ConfigString(remoteFs)

	letter, root := "", mountPoint
	if isLetter(mountPoint) {
		letter = strings.ToUpper(mountPoint[:2])
		name := id
		if name == "" {
			name = stateKey(remote)
		}
		root = filepath.Join(cfg.RootDir, name)
	}
	root = filepath.Clean(root)
	if err := Supported(root); err != nil {
		return nil, nil, "", err
	}
	// A copy of the remote that takes file times from listings where reading
	// our own is slow (S3): the engine needs a time for every version.
	serverTimes, ci := rfs.AddConfig(context.Background())
	ci.UseServerModTime = true
	remoteFs, err := rfs.NewFs(serverTimes, rfs.ConfigStringFull(v.Fs()))
	if err != nil {
		return nil, nil, "", fmt.Errorf("opening the remote: %w", err)
	}
	// Fail now, with a real reason, if the remote can't be listed.
	ctx, cancel := context.WithCancel(context.Background())
	listCtx, listCancel := context.WithTimeout(ctx, time.Minute)
	_, err = remoteFs.List(listCtx, "")
	listCancel()
	if err != nil {
		cancel()
		return nil, nil, "", fmt.Errorf("listing the remote: %w", err)
	}
	// Two drives on one folder could disagree about keeping deleted files,
	// and the second would change what Explorer knows under the first.
	free, err := reserve(expand(root, longName))
	if err != nil {
		cancel()
		return nil, nil, "", err
	}
	mounted := false
	defer func() {
		if !mounted {
			free()
		}
	}()
	// A drive whose folder or remote changed leaves its old folder behind.
	for dir, o := range owned(cfg.StateDir, id) {
		if !strings.EqualFold(o.Root, root) || o.Remote != remote {
			if kept, err := cleanup(cfg, dir, o); err != nil || len(kept) > 0 {
				cfg.Logf("old drive folder %s kept (%d files not uploaded) %v", o.Root, len(kept), err)
			}
		}
	}
	state, err := claimRoot(cfg.StateDir, root, remote, id)
	if err != nil {
		cancel()
		return nil, nil, "", err
	}
	if err := os.MkdirAll(root, 0o700); err != nil {
		cancel()
		return nil, nil, "", err
	}
	root = longName(root)
	store, err := engine.OpenStore(filepath.Join(state, itemsFile))
	if err != nil {
		cancel()
		return nil, nil, "", err
	}
	label := filepath.Base(root)
	if driveName == "" {
		driveName = label
	}
	canKeep := engine.CanKeepDeleted(remoteFs)
	keeps := opts.KeepDeleted && canKeep && !v.Opt.ReadOnly
	// Once File Explorer knows the folder, "send to Recycle Bin" can report
	// success for a file that then isn't in it. So it is only told where a
	// delete can't destroy anything.
	inExplorer := cfg.Explorer && (keeps || v.Opt.ReadOnly)
	if !inExplorer && shellRegistered(root) {
		// It was told before and shouldn't be now.
		unregisterShell(cfg, root)
		if shellRegistered(root) {
			// It still is, so deletes have to stay safe.
			if !v.Opt.ReadOnly {
				if !canKeep {
					cancel()
					return nil, nil, "", errors.New("File Explorer still lists this drive, and this server can't keep deleted files, so deleting wouldn't be safe. Remove the drive and add it again")
				}
				if !keeps {
					cfg.Notify("Still keeping deleted files", driveName+": Windows wouldn't remove the drive from File Explorer, so deleted files are still kept.")
				}
				keeps = true
			}
			inExplorer = cfg.Explorer
		}
	}
	// Before our own registration: Windows refuses Explorer's for a folder
	// registered another way, and ours then sets the exact policies.
	if inExplorer {
		removeFromExplorer(root) // the hand-made sidebar entry
		if err := registerShell(cfg, root, driveName); err != nil {
			cfg.Logf("%s: File Explorer won't show cloud status or \"Free up space\" for this drive: %v", driveName, err)
		}
	}
	if err := cfapi.Register(root, providerName, cfg.Version, []byte(remote), guidFor("provider")); err != nil {
		cancel()
		return nil, nil, "", fmt.Errorf("registering %s with Windows: %w", root, err)
	}
	host, _ := os.Hostname()
	f := newFolder(root)
	d := &drive{
		folder: f, cfg: cfg, ctx: ctx, cancel: cancel, keeps: keeps, canKeep: canKeep,
		dirty: map[string]bool{}, pulls: map[string]bool{}, fetches: map[int64]map[int]fetching{},
		kick: make(chan struct{}, 1), pullNow: make(chan struct{}, 1),
	}
	trashID, err := trashIDFor(cfg.StateDir, id, state)
	if err != nil {
		cancel()
		return nil, nil, "", err
	}
	d.engine = engine.New(engine.Config{
		Fs: remoteFs, Local: f, Store: store, ReadOnly: v.Opt.ReadOnly, KeepDeleted: keeps, TrashID: trashID,
		Encoding: encoder.OS, Settle: settle, ConfirmAfter: confirmAfter, Device: host, Notify: cfg.Notify, Logf: cfg.Logf,
	})
	if d.conn, err = cfapi.Connect(root, d.handle); err != nil {
		cancel()
		return nil, nil, "", fmt.Errorf("connecting %s: %w", root, err)
	}
	w, err := watch(root, d.changed)
	if err != nil {
		_ = d.conn.Close()
		cancel()
		return nil, nil, "", err
	}
	actual := mountPoint
	if letter != "" {
		if err := substitute(letter, root); err != nil {
			w.Close()
			_ = d.conn.Close()
			cancel()
			return nil, nil, "", fmt.Errorf("giving the folder the letter %s: %w", letter, err)
		}
		actual = letter
		if cfg.Explorer {
			setLetterLabel(letter, driveName)
		}
	}
	// A registered drive has its own sidebar entry.
	byHand := cfg.Explorer && letter == "" && !shellRegistered(root)
	if byHand {
		if err := addToExplorer(root, driveName); err != nil {
			cfg.Logf("adding %s to Explorer's sidebar: %v", label, err)
		}
	}
	mu.Lock()
	drives[strings.ToUpper(actual)] = d
	mu.Unlock()
	mounted = true

	d.wg.Add(3)
	go d.deleteLoop()
	go d.pushLoop()
	go d.pullLoop(remoteFs, time.Duration(v.Opt.DirCacheTime))
	if keeps && opts.KeepDeleted && opts.ExpireDays > 0 {
		d.wg.Add(1)
		go d.expireLoop(opts.ExpireDays)
	}

	done := make(chan error, 1)
	var stop sync.Once
	unmount := func() error {
		stop.Do(func() {
			mu.Lock()
			delete(drives, strings.ToUpper(actual))
			mu.Unlock()
			w.Close()
			// Deletes that have happened here but not yet on the server.
			flush, stopFlush := context.WithTimeout(context.Background(), 20*time.Second)
			d.commitDeletes(flush, 0)
			stopFlush()
			cancel()
			finished := make(chan struct{})
			go func() { d.wg.Wait(); close(finished) }()
			select {
			case <-finished:
			case <-time.After(15 * time.Second):
				cfg.Logf("%s: a transfer is still stopping", label)
			}
			if err := d.conn.Close(); err != nil {
				cfg.Logf("disconnecting %s: %v", root, err)
			}
			if letter != "" {
				unsubstitute(letter, root)
				if cfg.Explorer {
					clearLetterLabel(letter, driveName)
				}
			}
			if byHand {
				removeFromExplorer(root)
			}
			_ = store.Save()
			free()
			done <- nil
		})
		return nil
	}
	if letter != "" {
		return done, unmount, actual, nil
	}
	return done, unmount, "", nil
}

// ---- background work ----

func signal(c chan struct{}) {
	select {
	case c <- struct{}{}:
	default:
	}
}

// changed notes that something in dir did.
func (d *drive) changed(dir string, all bool) {
	d.mu.Lock()
	if all {
		d.all = true
	} else {
		d.dirty[dir] = true
	}
	d.mu.Unlock()
	signal(d.kick)
}

// take returns what changed since the last call.
func (d *drive) take() (dirs []string, all bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for k := range d.dirty {
		dirs = append(dirs, k)
	}
	all, d.all, d.dirty = d.all, false, map[string]bool{}
	return dirs, all
}

func (d *drive) pushLoop() {
	defer d.wg.Done()
	retry := time.NewTimer(2 * time.Second) // first pass: what changed while away
	defer retry.Stop()
	periodic := time.NewTicker(fullPush)
	defer periodic.Stop()
	wait := retryFirst
	for {
		full := false
		select {
		case <-d.ctx.Done():
			return
		case <-d.kick:
			select {
			case <-d.ctx.Done():
				return
			case <-time.After(debounce):
			}
		case <-retry.C:
			full = true
		case <-periodic.C:
			full = true
		}
		dirs, all := d.take()
		again := false
		if full || all {
			a, err := d.engine.PushAll(d.ctx)
			again = a || err != nil
			if err != nil && d.ctx.Err() == nil {
				d.cfg.Logf("sync %s: %v", d.folder.root, err)
			}
		} else {
			for _, dir := range dirs {
				a, err := d.engine.Push(d.ctx, dir, false)
				// A folder that has gone is not a problem.
				again = again || a || err != nil && !errors.Is(err, fs.ErrNotExist)
			}
		}
		d.cfg.Changed()
		if again {
			if !retry.Stop() {
				select {
				case <-retry.C:
				default:
				}
			}
			retry.Reset(wait)
			wait = min(2*wait, retryMax)
			if st := d.engine.Status(); len(st.Errors) == 0 {
				wait = retryFirst
			}
		} else {
			wait = retryFirst
		}
	}
}

// pullLoop looks for changes made elsewhere.
func (d *drive) pullLoop(f rfs.Fs, interval time.Duration) {
	defer d.wg.Done()
	if interval < 30*time.Second {
		interval = 30 * time.Second
	}
	if interval > 5*time.Minute {
		interval = 5 * time.Minute
	}
	if notify := f.Features().ChangeNotify; notify != nil {
		every := make(chan time.Duration, 1)
		every <- time.Minute
		notify(d.ctx, func(p string, kind rfs.EntryType) {
			dir := path.Dir(p)
			if dir == "." {
				dir = ""
			}
			d.mu.Lock()
			d.pulls[encodePath(dir)] = true
			d.mu.Unlock()
			signal(d.pullNow)
		}, every)
		interval = 15 * time.Minute // a backstop
	}
	if err := d.engine.Reopen(); err != nil {
		d.cfg.Logf("reopening %s: %v", d.folder.root, err)
	}
	t := time.NewTimer(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-d.ctx.Done():
			return
		case <-t.C:
			err := d.engine.PullAll(d.ctx)
			if err != nil && d.ctx.Err() == nil {
				d.cfg.Logf("refresh %s: %v", d.folder.root, err)
			}
			next := interval
			// A second look soon confirms what has been removed.
			if d.engine.Unconfirmed() {
				next = 15 * time.Second
			}
			t.Reset(next)
		case <-d.pullNow:
			select {
			case <-d.ctx.Done():
				return
			case <-time.After(debounce):
			}
			d.mu.Lock()
			dirs := d.pulls
			d.pulls = map[string]bool{}
			d.mu.Unlock()
			for dir := range dirs {
				if !d.engine.Opened(dir) {
					continue
				}
				if err := d.engine.Pull(d.ctx, dir); err != nil && d.ctx.Err() == nil {
					d.cfg.Logf("refresh %q: %v", dir, err)
				}
			}
			if d.engine.Unconfirmed() {
				t.Reset(15 * time.Second)
			}
		}
	}
}

func encodePath(p string) string {
	if p == "" {
		return ""
	}
	parts := strings.Split(p, "/")
	for i := range parts {
		parts[i] = encoder.OS.FromStandardName(parts[i])
	}
	return strings.Join(parts, "/")
}

// ---- Windows' requests ----

// handle runs on a Windows thread and must not block.
func (d *drive) handle(ev cfapi.Event) {
	rel, inside := d.folder.rel(ev.Path)
	switch ev.Type {
	case cfapi.CallbackFetchData:
		ctx, cancel := context.WithCancel(d.ctx)
		d.mu.Lock()
		d.nextID++
		id := d.nextID
		if d.fetches[ev.Key()] == nil {
			d.fetches[ev.Key()] = map[int]fetching{}
		}
		d.fetches[ev.Key()][id] = fetching{offset: ev.Offset, length: ev.Length, cancel: cancel}
		d.mu.Unlock()
		go func() {
			defer func() {
				cancel()
				d.mu.Lock()
				delete(d.fetches[ev.Key()], id)
				if len(d.fetches[ev.Key()]) == 0 {
					delete(d.fetches, ev.Key())
				}
				d.mu.Unlock()
			}()
			d.fetch(ctx, ev, rel, inside)
		}()
	case cfapi.CallbackCancelFetchData:
		d.mu.Lock()
		for _, f := range d.fetches[ev.Key()] {
			// Only the ranges Windows no longer wants.
			if f.offset < ev.Offset+ev.Length && ev.Offset < f.offset+f.length {
				f.cancel()
			}
		}
		d.mu.Unlock()
	case cfapi.CallbackFetchPlaceholders:
		go d.populate(ev, rel, inside)
	case cfapi.CallbackNotifyDelete:
		go d.delete(ev, rel, inside)
	case cfapi.CallbackNotifyDeleteCompletion:
		// Not proof of anything: the shell completes deletes it then takes
		// back. deleteLoop looks at what is really there.
	case cfapi.CallbackNotifyRename:
		go d.rename(ev, rel, inside)
	case cfapi.CallbackNotifyRenameCompletion:
		// Path is the new place, Target the old one.
		old, oldInside := d.folder.rel(ev.Target)
		if oldInside {
			d.engine.Settled(old)
			d.changed(parentDir(old), false)
		}
		if inside {
			d.engine.Settled(rel)
			d.changed(parentDir(rel), false)
		}
	}
}

func parentDir(rel string) string {
	if i := strings.LastIndex(rel, "/"); i >= 0 {
		return rel[:i]
	}
	return ""
}

func (d *drive) fetch(ctx context.Context, ev cfapi.Event, rel string, inside bool) {
	pos := ev.Offset
	err := error(rfs.ErrorObjectNotFound)
	if inside {
		err = d.engine.Fetch(ctx, rel, ev.FileSize, ev.Offset, ev.Length, fetchAlign, fetchChunk, func(off int64, b []byte) error {
			if err := cfapi.Transfer(ev.Request, off, b); err != nil {
				return err
			}
			pos = off + int64(len(b))
			return nil
		})
	}
	if err == nil || ctx.Err() != nil {
		return
	}
	d.cfg.Logf("download %q: %v", rel, err)
	// Most often it changed on the server: show the new version now.
	d.mu.Lock()
	d.pulls[parentDir(rel)] = true
	d.mu.Unlock()
	if left := ev.Offset + ev.Length - pos; left > 0 {
		if err := cfapi.FailTransfer(ev.Request, pos, left, windows.STATUS_CLOUD_FILE_UNSUCCESSFUL); err != nil {
			d.cfg.Logf("download %q: %v", rel, err)
		}
	}
	signal(d.pullNow)
}

func (d *drive) populate(ev cfapi.Event, rel string, inside bool) {
	ctx, cancel := context.WithTimeout(d.ctx, answerWithin)
	defer cancel()
	var (
		shown []engine.Placeholder
		err   = errors.New("outside the drive")
	)
	if inside {
		shown, err = d.engine.Populate(ctx, rel)
	}
	if err != nil {
		d.cfg.Logf("open folder %q (%q, drive folder %q): %v", rel, ev.Path, d.folder.root, err)
		_, _ = cfapi.TransferPlaceholders(ev.Request, nil, windows.STATUS_CLOUD_FILE_NETWORK_UNAVAILABLE)
		return
	}
	if err := d.engine.MarkOpened(rel); err != nil {
		d.cfg.Logf("open folder %q: %v", rel, err)
		_, _ = cfapi.TransferPlaceholders(ev.Request, nil, windows.STATUS_CLOUD_FILE_UNSUCCESSFUL)
		return
	}
	items := make([]cfapi.Item, len(shown))
	for i, p := range shown {
		items[i] = toItem(p)
	}
	each, err := cfapi.TransferPlaceholders(ev.Request, items, windows.STATUS_SUCCESS)
	var made []engine.Placeholder
	for i, p := range shown {
		if i < len(each) && each[i] == nil {
			made = append(made, p)
		}
	}
	if err != nil {
		d.cfg.Logf("open folder %q: %v", rel, err)
		if len(made) == 0 {
			return
		}
	}
	d.engine.Populated(rel, made)
	// Anything already there that we didn't make gets compared.
	d.changed(rel, false)
}

func status(err error) windows.NTStatus {
	switch {
	case err == nil:
		return windows.STATUS_SUCCESS
	case errors.Is(err, engine.ErrBusy):
		return windows.STATUS_CLOUD_FILE_IN_USE
	case errors.Is(err, engine.ErrReadOnly), errors.Is(err, engine.ErrExists), errors.Is(err, engine.ErrRemoteChanged), errors.Is(err, errCopyInstead):
		return windows.STATUS_CLOUD_FILE_ACCESS_DENIED
	}
	return windows.STATUS_CLOUD_FILE_UNSUCCESSFUL
}

func answer(err error) string {
	if err == nil {
		return "allowed"
	}
	return "refused: " + err.Error()
}

func (d *drive) refused(what, rel string, err error) {
	d.cfg.Logf("%s %q refused: %v", what, rel, err)
	d.cfg.Notify("Couldn't "+what+" "+path.Base(rel), err.Error())
	d.mu.Lock()
	d.pulls[parentDir(rel)] = true
	d.mu.Unlock()
	signal(d.pullNow)
}

func (d *drive) delete(ev cfapi.Event, rel string, inside bool) {
	var err error
	switch {
	case !inside:
		// Windows only asks about this drive, so the path wasn't
		// understood: refuse rather than guess.
		err = fmt.Errorf("unrecognised path %q", ev.Path)
		d.cfg.Logf("delete refused: %v (drive folder %q)", err, d.folder.root)
	case d.folder.isOurs(rel):
	case ev.Flags&cfapi.DeleteIsUndelete != 0:
		d.engine.Undelete(rel)
	case rel == "":
		err = errors.New("disconnect the drive in Enter Space Light instead of deleting its folder")
	default:
		ctx, cancel := context.WithTimeout(d.ctx, answerWithin)
		defer cancel()
		// Only approval: the server changes when the item has gone.
		err = d.engine.Deleting(ctx, rel, ev.Flags&cfapi.DeleteIsDirectory != 0)
		if err != nil {
			d.refused("delete", rel, err)
		}
	}
	d.cfg.Logf("delete %q: %s", rel, answer(err))
	if aerr := cfapi.AckDelete(ev.Request, status(err)); aerr != nil {
		d.cfg.Logf("delete %q: %v", rel, aerr)
	}
}

func (d *drive) deleteLoop() {
	defer d.wg.Done()
	t := time.NewTicker(time.Second)
	defer t.Stop()
	for {
		select {
		case <-d.ctx.Done():
			return
		case <-t.C:
			if d.engine.DeletesPending() > 0 {
				d.commitDeletes(d.ctx, deleteAfter)
			}
		}
	}
}

func (d *drive) commitDeletes(ctx context.Context, wait time.Duration) {
	for rel, err := range d.engine.CommitDeletes(ctx, wait) {
		// The server still has it, so it will show again.
		d.refused("delete", rel, err)
	}
}

var errCopyInstead = errors.New("some of it hasn't been downloaded to this PC, so it can't be moved or put in the Recycle Bin; copy it instead, or delete it with Shift+Delete")

func (d *drive) rename(ev cfapi.Event, rel string, inside bool) {
	to, toInside := d.folder.rel(ev.Target)
	isDir := ev.Flags&cfapi.RenameIsDirectory != 0
	ctx, cancel := context.WithTimeout(d.ctx, answerWithin)
	defer cancel()
	var err error
	switch {
	case !inside && ev.Flags&cfapi.RenameSourceInScope != 0, inside && !toInside && ev.Flags&cfapi.RenameTargetInScope != 0:
		// Windows says it is in the drive but the path wasn't understood.
		// Guessing "moved out" would delete from the server.
		err = fmt.Errorf("unrecognised path %q → %q", ev.Path, ev.Target)
		d.cfg.Logf("move refused: %v (drive folder %q)", err, d.folder.root)
	case !inside: // moved in from outside: the next push uploads it
	case d.folder.isOurs(rel):
	case rel == "":
		err = errors.New("disconnect the drive in Enter Space Light instead of moving its folder")
	case toInside:
		err = d.engine.Rename(ctx, rel, to, isDir)
	default:
		err = d.moveOut(ctx, rel, isDir)
	}
	if err != nil {
		d.refused("move", rel, err)
	}
	d.cfg.Logf("move %q → %q: %s", rel, to, answer(err))
	if aerr := cfapi.AckRename(ev.Request, status(err)); aerr != nil {
		d.cfg.Logf("move %q: %v", rel, aerr)
	}
}

// moveOut handles a move out of the drive (including to the Recycle Bin).
// The server's copy may only go if what is being moved is really here, and,
// as with a delete, only once it has gone: the move can still fail.
func (d *drive) moveOut(ctx context.Context, rel string, isDir bool) error {
	if err := d.engine.SettleDeletes(ctx, rel); err != nil {
		return err
	}
	var items []string
	var dirs []bool
	var walk func(rel string, isDir bool) error
	walk = func(rel string, isDir bool) error {
		if isDir {
			if !d.engine.Opened(rel) {
				return errCopyInstead
			}
			children, err := d.folder.List(rel)
			if err != nil {
				return err
			}
			for _, c := range children {
				if err := walk(rel+"/"+c.Name, c.Dir); err != nil {
					return err
				}
			}
		} else {
			e, ok, err := d.folder.Stat(rel)
			if err != nil {
				return err
			}
			if !ok || !e.OnDisk {
				return errCopyInstead
			}
		}
		items, dirs = append(items, rel), append(dirs, isDir)
		return nil
	}
	if err := walk(rel, isDir); err != nil {
		return err
	}
	for i, item := range items {
		if err := d.engine.Deleting(ctx, item, dirs[i]); err != nil {
			d.engine.Undelete(rel)
			return err
		}
	}
	return nil
}

// ---- removing drives ----

// RemoveAll does what Remove does for every drive, for uninstalling.
func RemoveAll() (kept []string, err error) {
	mu.Lock()
	cfg := config
	mu.Unlock()
	entries, rerr := os.ReadDir(cfg.StateDir)
	if errors.Is(rerr, os.ErrNotExist) {
		return nil, nil
	}
	if rerr != nil {
		return nil, rerr
	}
	for _, e := range entries {
		dir := filepath.Join(cfg.StateDir, e.Name())
		o, oerr := readOwner(dir)
		if oerr != nil {
			continue
		}
		k, cerr := cleanup(cfg, dir, o)
		for _, rel := range k {
			kept = append(kept, filepath.Join(o.Root, rel))
		}
		if cerr != nil && err == nil {
			err = cerr
		}
	}
	return kept, err
}

// ---- removing one ----

// Remove takes away a deleted drive's folder: placeholders go, anything not
// uploaded stays. kept lists what stayed.
func Remove(driveID string) (kept []string, err error) {
	mu.Lock()
	cfg := config
	mu.Unlock()
	for dir, o := range owned(cfg.StateDir, driveID) {
		k, e := cleanup(cfg, dir, o)
		for _, rel := range k {
			kept = append(kept, filepath.Join(o.Root, rel))
		}
		if e != nil && err == nil {
			err = e
		}
	}
	return kept, err
}

func connected(root string) bool {
	mu.Lock()
	defer mu.Unlock()
	for _, d := range drives {
		if strings.EqualFold(d.folder.root, root) {
			return true
		}
	}
	return false
}

func cleanup(cfg Config, stateDir string, o owner) (kept []string, err error) {
	if _, err := os.Stat(o.Root); errors.Is(err, os.ErrNotExist) {
		return nil, os.RemoveAll(stateDir)
	}
	f := newFolder(longName(o.Root))
	if connected(f.root) {
		return nil, fmt.Errorf("%s is still connected", f.root)
	}
	// The records say what the server is known to have.
	store, err := engine.OpenStore(filepath.Join(stateDir, itemsFile))
	if err != nil {
		return nil, err
	}
	// Windows only lets a placeholder folder be read while its provider is
	// connected, so be one that lists nothing and agrees to everything.
	conn, err := cfapi.Connect(f.root, func(ev cfapi.Event) {
		go func() {
			switch ev.Type {
			case cfapi.CallbackFetchPlaceholders:
				_, _ = cfapi.TransferPlaceholders(ev.Request, nil, windows.STATUS_SUCCESS)
			case cfapi.CallbackFetchData:
				_ = cfapi.FailTransfer(ev.Request, ev.Offset, ev.Length, windows.STATUS_CLOUD_FILE_UNSUCCESSFUL)
			case cfapi.CallbackNotifyDelete:
				_ = cfapi.AckDelete(ev.Request, windows.STATUS_SUCCESS)
			case cfapi.CallbackNotifyRename:
				_ = cfapi.AckRename(ev.Request, windows.STATUS_SUCCESS)
			}
		}()
	})
	if err != nil {
		// Someone else is serving it, or Windows can't say what's inside:
		// leave it all alone.
		return nil, fmt.Errorf("clearing %s: %w", f.root, err)
	}
	var clear func(dir string)
	clear = func(dir string) {
		entries, lerr := f.List(dir)
		if lerr != nil {
			cfg.Logf("clearing %q: %v", dir, lerr)
			kept = append(kept, dir)
			return
		}
		for _, e := range entries {
			rel := strings.TrimPrefix(dir+"/"+e.Name, "/")
			switch {
			case e.Dir:
				clear(rel)
				if e.State != engine.StateNew {
					// Only if empty.
					if everr := f.Evict(rel); everr != nil && !errors.Is(everr, engine.ErrChanged) {
						cfg.Logf("clearing %q: %v", rel, everr)
					}
				}
			case e.State == engine.StateSynced && removable(store, rel, e):
				if everr := f.Evict(rel); everr != nil {
					kept = append(kept, rel)
				}
			default:
				kept = append(kept, rel)
			}
		}
	}
	clear("")
	if cerr := conn.Close(); cerr != nil {
		cfg.Logf("clearing %s: %v", f.root, cerr)
	}
	removeFromExplorer(o.Root)
	if err := cfapi.Unregister(o.Root); err != nil {
		return kept, err
	}
	if long := longName(o.Root); shellRegistered(long) {
		unregisterShell(cfg, long)
	}
	if len(kept) > 0 {
		// The folder now holds ordinary files; forget it was a drive.
		return kept, os.RemoveAll(stateDir)
	}
	if err := os.Remove(o.Root); err != nil && !errors.Is(err, os.ErrNotExist) {
		// Say what is there; it stays.
		if left, lerr := os.ReadDir(o.Root); lerr == nil {
			for _, e := range left {
				kept = append(kept, e.Name())
			}
		}
		return kept, errors.Join(err, os.RemoveAll(stateDir))
	}
	return nil, os.RemoveAll(stateDir)
}

// removable: a placeholder with no content loses nothing by going. A
// downloaded copy only goes if the records confirm the server has that file;
// "in sync" alone doesn't (after a half-finished move out, say).
func removable(store *engine.Store, rel string, e engine.Entry) bool {
	if !e.HasData {
		return true
	}
	_, known := store.Get(rel)
	return known
}
