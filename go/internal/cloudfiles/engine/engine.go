package engine

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/accounting"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/lib/encoder"
	"golang.org/x/text/unicode/norm"
)

// Errors that refuse a user's delete or rename.
var (
	ErrStale         = errors.New("the server has a newer version; try again in a moment")
	ErrReadOnly      = errors.New("this drive is read-only")
	ErrRemoteChanged = errors.New("it was changed on the server; look again before removing it")
	ErrNotEmpty      = errors.New("the folder on the server still has items in it")
	ErrExists        = errors.New("the server already has a different item with that name")
	ErrUnsyncedName  = errors.New("files named like that aren't synced (temporary and unfinished downloads); choose another name")
)

// saveWindow is how long a path is left alone while an editor is saving over
// it, and completionWindow how long while Windows finishes a delete or rename
// (in case it never says it has).
const (
	saveWindow       = 30 * time.Second
	completionWindow = 30 * time.Second
)

// errOutdated: the server changed after a listing was taken.
var errOutdated = errors.New("the listing is out of date")

// errConflicted tells push that a conflict copy was made.
var errConflicted = errors.New("kept both versions")

// partSuffix names uploads in progress on remotes that show partial files.
const partSuffix = ".esl-partial"

// Config wires an Engine.
type Config struct {
	Fs       fs.Fs
	Local    Local
	Store    *Store
	ReadOnly bool
	// KeepDeleted moves deleted files into a folder on the server instead
	// of destroying them. Only set it where CanKeepDeleted says yes.
	KeepDeleted bool
	// TrashID marks the trash folders of this drive on this computer, which
	// are the only ones it expires. Six letters and digits.
	TrashID string
	// Encoding makes remote names legal in the local folder.
	Encoding encoder.MultiEncoder
	// Settle is how long a file must be left alone before it is uploaded.
	Settle time.Duration
	// Notify tells the user about something done on their behalf.
	Notify func(title, body string)
	// ConfirmAfter is how long, besides a second listing, before something
	// missing from the server is believed gone: some servers take a moment
	// to show what was just written.
	ConfirmAfter time.Duration
	// Device names this computer in the names of conflict copies.
	Device string
	Logf   func(format string, args ...any)
	Now    func() time.Time
}

// Engine syncs one folder with one remote.
type Engine struct {
	c Config
	// mu orders deletes, renames and the applying of listings. It is never
	// held while listing or transferring, and waiting for it can give up.
	mu     chan struct{}
	claims *claims
	pushMu sync.Mutex // one push pass at a time
	// gen counts changes made to the server. A listing taken before one is
	// out of date and is thrown away.
	gen     atomic.Uint64
	missing map[string]miss
	pending atomic.Int32
	// again is set when something was left for later.
	again atomic.Bool

	failMu   sync.Mutex // guards the maps below
	failed   map[string]string
	skipped  map[string]bool
	rejected map[string]rejection
	// deleting holds approved deletes not yet seen to happen.
	deleting map[string]deletion
	deletes  int
	// aside holds saves in progress, by the original's path.
	aside map[string]abandoned

	// trashID marks the trash folders this engine makes. tried is guarded
	// by mu, and trashMu keeps restoring and emptying apart.
	trashID string
	tried   map[string]attempt
	trashMu sync.Mutex
}

// rejection counts uploads of one version that the server stored wrongly.
type rejection struct {
	stamp Stamp
	count int
}

// A damaged transfer succeeds when sent again; a server that rewrites files
// never will.
const maxRejections = 3

type miss struct {
	count int
	since time.Time
}

func (e *Engine) lock(ctx context.Context) error {
	select {
	case e.mu <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ErrBusy
	}
}

func (e *Engine) unlock() { <-e.mu }

func (e *Engine) reject(rel string, s Stamp) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	r := e.rejected[rel]
	if r.stamp != s {
		r = rejection{stamp: s}
	}
	r.count++
	e.rejected[rel] = r
}

func (e *Engine) wasRejected(rel string, s Stamp) bool {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	r, ok := e.rejected[rel]
	return ok && r.stamp == s && r.count >= maxRejections
}

// New builds an engine.
func New(c Config) *Engine {
	if c.Logf == nil {
		c.Logf = func(string, ...any) {}
	}
	if c.Now == nil {
		c.Now = time.Now
	}
	if !ValidTrashID(c.TrashID) {
		c.TrashID = NewTrashID()
	}
	if c.Device == "" {
		c.Device = "this computer"
	}
	return &Engine{c: c, mu: make(chan struct{}, 1), claims: newClaims(), missing: map[string]miss{},
		failed: map[string]string{}, skipped: map[string]bool{}, rejected: map[string]rejection{}, aside: map[string]abandoned{}, deleting: map[string]deletion{},
		trashID: c.TrashID, tried: map[string]attempt{}}
}

// ---- names ----

func join(dir, name string) string {
	if dir == "" {
		return name
	}
	return dir + "/" + name
}

func parent(rel string) string {
	if i := strings.LastIndex(rel, "/"); i >= 0 {
		return rel[:i]
	}
	return ""
}

// fold is how Windows compares names: without regard to case.
func fold(name string) string { return strings.ToLower(norm.NFC.String(name)) }

// remotePath turns a local path into the remote's names.
func (e *Engine) remotePath(rel string) string {
	if rel == "" {
		return ""
	}
	parts := strings.Split(rel, "/")
	for i := range parts {
		parts[i] = e.c.Encoding.ToStandardName(parts[i])
	}
	return strings.Join(parts, "/")
}

// Ignored reports names that are never uploaded: editors' scratch files, what
// Windows scatters around, and Enter Space's own records. Folders are only
// ignored by exact name: one called "old.tmp" is a folder like any other.
func Ignored(name string, dir bool) bool {
	l := strings.ToLower(name)
	if dir {
		return l == ".enterspace" || l == "$recycle.bin" || l == "system volume information"
	}
	if junk(l) || l == ".enterspace" {
		return true
	}
	if strings.HasPrefix(l, "~$") || strings.HasPrefix(l, ".~lock.") || strings.HasSuffix(l, partSuffix) {
		return true
	}
	return strings.HasSuffix(l, ".tmp") || strings.HasSuffix(l, ".crdownload") || strings.HasSuffix(l, ".partial")
}

// savingAside reports a rename that may be a program moving an original out
// of the way while it saves: in the same folder, to a temporary name. Which
// names programs use can't be listed, so any ".tmp" (or Office's "~$") is
// given the benefit of the doubt, and undone if no new version arrives.
func savingAside(from, to string) bool {
	l := strings.ToLower(path.Base(to))
	return parent(from) == parent(to) && !junk(l) &&
		(strings.HasSuffix(l, ".tmp") || strings.HasPrefix(l, "~$"))
}

// abandoned is a save that never arrived.
type abandoned struct {
	to       string
	deadline time.Time
}

// restoreAbandonedSaves renames an original back when nothing replaced it:
// it was a real rename to a name that isn't synced, and left alone the file
// would be one the server doesn't have under that name and can't be opened.
func (e *Engine) restoreAbandonedSaves() {
	e.failMu.Lock()
	due := map[string]string{}
	for from, a := range e.aside {
		if !e.c.Now().Before(a.deadline) {
			due[from] = a.to
		}
	}
	e.failMu.Unlock()
	for from, to := range due {
		err := e.restore(from, to)
		if err != nil {
			e.result(to, err)
			continue // tried again next time
		}
		e.failMu.Lock()
		delete(e.aside, from)
		delete(e.failed, to)
		e.failMu.Unlock()
	}
}

func (e *Engine) restore(from, to string) error {
	if e.claims.claimed(from) || e.claims.claimed(to) {
		return ErrBusy
	}
	if _, there, err := e.c.Local.Stat(from); err != nil || there {
		return err // something is there: the save happened another way
	}
	l, there, err := e.c.Local.Stat(to)
	if err != nil || !there || l.Dir || l.State == StateNew {
		return err
	}
	if err := e.c.Local.MoveAside(to, path.Base(from)); err != nil {
		return err
	}
	e.c.Logf("%q isn't a name that syncs, and nothing took %q's place: renamed it back", to, from)
	if e.c.Notify != nil {
		e.c.Notify("Renamed back: "+path.Base(from), "Files ending in .tmp aren't synced, so it has its old name again.")
	}
	return nil
}

func (e *Engine) savesPending() bool {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	return len(e.aside) > 0
}

// junk is clutter// junk is clutter that file managers recreate, not anyone's work.
func junk(lower string) bool {
	return lower == "desktop.ini" || lower == "thumbs.db" || lower == ".ds_store"
}

// ---- status ----

// Status is what the app shows about a drive.
type Status struct {
	// Pending counts changes still waiting to be uploaded.
	Pending int
	// Errors maps paths to why they couldn't be synced.
	Errors map[string]string
}

// Status returns the current state. It never waits for a sync in progress.
func (e *Engine) Status() Status {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	out := Status{Pending: int(e.pending.Load()), Errors: make(map[string]string, len(e.failed))}
	for k, v := range e.failed {
		out.Errors[k] = v
	}
	return out
}

func (e *Engine) result(rel string, err error) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	switch {
	case err == nil:
		delete(e.failed, rel)
	case errors.Is(err, ErrBusy) || errors.Is(err, ErrChanged):
		e.again.Store(true)
	default:
		if e.failed[rel] != err.Error() {
			e.c.Logf("sync %q: %v", rel, err)
		}
		e.failed[rel] = err.Error()
		e.again.Store(true)
	}
}

// ---- remote ----

type remoteItem struct {
	name string // local name
	dir  bool
	size int64
	mod  time.Time
	obj  fs.Object
}

func (r remoteItem) placeholder() Placeholder {
	return Placeholder{Name: r.name, Dir: r.dir, Size: r.size, ModTime: r.mod}
}

func (e *Engine) skip(rel, why string) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	if !e.skipped[rel] {
		e.skipped[rel] = true
		e.c.Logf("not shown: %q %s", rel, why)
	}
}

// list reads one remote folder, keyed by folded local name.
func (e *Engine) list(ctx context.Context, dir string) (map[string]remoteItem, error) {
	entries, err := e.c.Fs.List(ctx, e.remotePath(dir))
	if err != nil {
		return nil, err
	}
	out := make(map[string]remoteItem, len(entries))
	for _, en := range entries {
		base := path.Base(en.Remote())
		name := e.c.Encoding.FromStandardName(base)
		_, isDir := en.(fs.Directory)
		if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\`) || Ignored(name, isDir) {
			continue
		}
		it := remoteItem{name: name, mod: en.ModTime(ctx)}
		switch x := en.(type) {
		case fs.Directory:
			it.dir = true
		case fs.Object:
			it.obj, it.size = x, x.Size()
			if it.size < 0 {
				e.skip(join(dir, name), "has no fixed size (an online document); open it on the provider's website")
				continue
			}
		default:
			continue
		}
		k := fold(name)
		if prev, dup := out[k]; dup {
			// Stay with the one this computer already has: switching
			// would aim its deletes and edits at the other file. Failing
			// that, the same one every time, whatever order they come in.
			e.skip(join(dir, name), "differs only in capital letters from another item")
			_, havePrev := e.c.Store.Get(join(dir, prev.name))
			_, haveThis := e.c.Store.Get(join(dir, it.name))
			if havePrev && !haveThis || havePrev == haveThis && prev.name <= it.name {
				continue
			}
		}
		out[k] = it
	}
	return out, nil
}

// stat looks one path up on the remote: (nil, nil) means it isn't there.
func (e *Engine) stat(ctx context.Context, rel string) (*remoteItem, error) {
	items, err := e.list(ctx, parent(rel))
	if errors.Is(err, fs.ErrorDirNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if it, ok := items[fold(path.Base(rel))]; ok {
		return &it, nil
	}
	return nil, nil
}

// ---- remote → local ----

// Populate lists a folder Windows is opening for the first time. It reads
// only the server, never the local folder (that would call back into Windows
// while it waits), and takes no locks.
func (e *Engine) Populate(ctx context.Context, dir string) ([]Placeholder, error) {
	items, err := e.list(ctx, dir)
	if err != nil {
		return nil, err
	}
	out := make([]Placeholder, 0, len(items))
	for _, it := range items {
		p := it.placeholder()
		if !it.dir {
			p.Print = e.print(ctx, it.obj)
		}
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// Populated records which of them now exist. It is only given the ones
// Windows actually created.
func (e *Engine) Populated(dir string, shown []Placeholder) {
	for _, p := range shown {
		e.c.Store.Put(join(dir, p.Name), Record{Dir: p.Dir, Print: p.Print})
	}
	e.c.Store.Put(dir, Record{Dir: true, Listed: true})
	_ = e.c.Store.Save()
}

// Pull brings one folder up to date with the remote.
func (e *Engine) Pull(ctx context.Context, dir string) error {
	e.restoreAbandonedSaves()
	for range 4 {
		gen := e.gen.Load()
		items, err := e.list(ctx, dir)
		if err != nil {
			// Including "folder not found": the parent's listing decides
			// whether a folder is gone. For the root it usually means the
			// remote is unavailable.
			return fmt.Errorf("listing %q: %w", dir, err)
		}
		if err := e.lock(ctx); err != nil {
			return err
		}
		if e.gen.Load() != gen {
			e.unlock()
			continue
		}
		err = e.apply(ctx, dir, items, gen)
		if errors.Is(err, errOutdated) {
			e.unlock()
			continue
		}
		if serr := e.c.Store.Save(); err == nil {
			err = serr
		}
		e.unlock()
		return err
	}
	e.again.Store(true) // busy: next time
	return nil
}

// PullAll refreshes every folder that has been opened, parents first.
func (e *Engine) PullAll(ctx context.Context) error {
	var first error
	for _, dir := range e.c.Store.ListedDirs() {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if dir != "" {
			if r, ok := e.c.Store.Get(dir); !ok || !r.Listed {
				continue // removed while refreshing its parent
			}
		}
		err := e.Pull(ctx, dir)
		// A folder removed on the server: its parent's listing decides.
		if dir != "" && errors.Is(err, fs.ErrorDirNotFound) {
			e.again.Store(true)
			continue
		}
		if err != nil && first == nil {
			first = err
		}
	}
	return first
}

// apply brings a folder in line with a listing of it.
func (e *Engine) apply(ctx context.Context, dir string, items map[string]remoteItem, gen uint64) error {
	local, err := e.c.Local.List(dir)
	if err != nil {
		return err
	}
	// An upload that finished while the folder was being read: it counts
	// itself before giving up its claim, so this can't miss it.
	if e.gen.Load() != gen {
		return errOutdated
	}
	byName := make(map[string]Entry, len(local))
	for _, l := range local {
		byName[fold(l.Name)] = l
	}

	var create []remoteItem
	for k, it := range items {
		l, ok := byName[k]
		if !ok {
			if e.leaveAlone(join(dir, it.name)) {
				continue
			}
			create = append(create, it)
			continue
		}
		rel := join(dir, l.Name)
		delete(e.missing, rel)
		if l.State != StateSynced || l.Dir != it.dir || e.leaveAlone(rel) {
			continue // Push deals with it
		}
		rec, known := e.c.Store.Get(rel)
		if it.dir {
			if !known {
				e.c.Store.Put(rel, Record{Dir: true})
			}
			continue
		}
		now := e.print(ctx, it.obj)
		switch {
		case known && samePrint(rec.Print, now):
		case !known && l.Size == it.size && sameTime(l.ModTime, it.mod, e.c.Fs.Precision()):
			e.c.Store.Put(rel, Record{Print: now})
		case !known && l.HasData:
			// A downloaded copy nothing vouches for may be the only one:
			// Push compares it with the server's, or keeps both.
			e.again.Store(true)
		default:
			err := e.c.Local.Refresh(rel, it.placeholder())
			if err == nil {
				e.c.Store.Put(rel, Record{Print: now})
			}
			e.result(rel, err)
		}
	}
	e.create(ctx, dir, create)

	for k, l := range byName {
		if _, ok := items[k]; ok || Ignored(l.Name, l.Dir) {
			continue
		}
		rel := join(dir, l.Name)
		if e.leaveAlone(rel) {
			continue
		}
		rec, known := e.c.Store.Get(rel)
		// Only something we know the server had, and that has nothing
		// unsent here, can be treated as removed on the server.
		if !known || l.State != StateSynced || rec.Dir != l.Dir {
			continue
		}
		m := e.missing[rel]
		if m.count == 0 {
			m.since = e.c.Now()
		}
		m.count++
		e.missing[rel] = m
		if m.count < 2 || e.c.Now().Sub(m.since) < e.c.ConfirmAfter {
			e.again.Store(true)
			continue
		}
		if l.Dir {
			e.evictTree(rel)
			continue
		}
		// Ask for it by name too before believing it has gone.
		if _, err := e.c.Fs.NewObject(ctx, e.remotePath(rel)); !errors.Is(err, fs.ErrorObjectNotFound) && !errors.Is(err, fs.ErrorDirNotFound) {
			e.again.Store(true)
			continue
		}
		err := e.c.Local.Evict(rel)
		if err == nil {
			e.c.Store.Forget(rel)
			delete(e.missing, rel)
		}
		e.result(rel, err)
	}
	return nil
}

// create adds placeholders and records the ones it made. Something already
// there (saved while the server was being listed) is not ours to describe:
// recording the server's version for it would let it overwrite that version.
// One name the folder can't hold must not stop the others.
func (e *Engine) create(ctx context.Context, dir string, create []remoteItem) {
	if len(create) == 0 {
		return
	}
	made := func(it remoteItem, ok bool) {
		if !ok {
			e.again.Store(true) // the next pull looks at it
			return
		}
		rel := join(dir, it.name)
		delete(e.missing, rel)
		if it.dir {
			e.c.Store.Put(rel, Record{Dir: true})
		} else {
			e.c.Store.Put(rel, Record{Print: e.print(ctx, it.obj)})
		}
	}
	ps := make([]Placeholder, len(create))
	for i, it := range create {
		ps[i] = it.placeholder()
	}
	if ok, err := e.c.Local.Create(dir, ps); err == nil {
		for i, it := range create {
			made(it, ok[i])
		}
		return
	}
	for i, it := range create {
		ok, err := e.c.Local.Create(dir, ps[i:i+1])
		if err == nil {
			made(it, ok[0])
		}
		e.result(join(dir, it.name), err)
	}
}

// evictTree removes a folder the server no longer has, keeping anything that
// hasn't been uploaded. Records are only dropped for what was removed: one
// dropped early would make a file that was merely in use look new, and it
// would be sent back.
func (e *Engine) evictTree(dir string) {
	// Object stores have no real folders: an empty one made here is simply
	// not listed, and must not be removed for that.
	emptyOK := !e.c.Fs.Features().CanHaveEmptyDirectories
	rec, _ := e.c.Store.Get(dir)
	var children []Entry
	if rec.Listed {
		var err error
		if children, err = e.c.Local.List(dir); err != nil {
			e.result(dir, err)
			return
		}
	}
	if len(children) == 0 && emptyOK {
		delete(e.missing, dir)
		return
	}
	unsent, waiting := false, false
	for _, c := range children {
		rel := join(dir, c.Name)
		_, known := e.c.Store.Get(rel)
		switch {
		case Ignored(c.Name, c.Dir):
			// Never uploaded (a lock file, desktop.ini): no reason to put
			// the folder back on the server. It stays here with it.
			waiting = true
		case !known || c.State != StateSynced:
			unsent = true
		case e.leaveAlone(rel):
			waiting = true
		case c.Dir:
			e.evictTree(rel)
			if _, still, _ := e.c.Local.Stat(rel); still {
				if _, known := e.c.Store.Get(rel); known {
					waiting = true
				} else {
					unsent = true
				}
			}
		default:
			if err := e.c.Local.Evict(rel); err == nil {
				e.c.Store.Forget(rel)
				delete(e.missing, rel)
			} else {
				waiting = true
			}
		}
	}
	if !unsent && !waiting {
		err := e.c.Local.Evict(dir)
		if err == nil {
			e.c.Store.Forget(dir)
			delete(e.missing, dir)
			return
		}
		unsent = !waiting && errors.Is(err, ErrChanged)
	}
	if unsent {
		// Push puts the folder, and what hasn't been sent, back on the
		// server.
		e.c.Logf("keeping %q: it has files that haven't been uploaded", dir)
		e.c.Store.Drop(dir)
		delete(e.missing, dir)
	}
	e.again.Store(true)
}

func sameTime(a, b time.Time, precision time.Duration) bool {
	if precision == fs.ModTimeNotSupported {
		return true
	}
	if precision < 2*time.Second {
		precision = 2 * time.Second
	}
	d := a.Sub(b)
	return d < precision && d > -precision
}

// ---- local → remote ----

// Push uploads what changed in dir, and below it when deep is set. It reports
// whether anything was left for later.
func (e *Engine) Push(ctx context.Context, dir string, deep bool) (again bool, err error) {
	e.pushMu.Lock()
	defer e.pushMu.Unlock()
	e.again.Store(false)
	e.restoreAbandonedSaves()
	if e.savesPending() {
		e.again.Store(true)
	}
	err = e.push(ctx, dir, deep)
	if serr := e.c.Store.Save(); err == nil {
		err = serr
	}
	return e.again.Load(), err
}

// PushAll uploads every pending change in the folders that have been opened.
func (e *Engine) PushAll(ctx context.Context) (again bool, err error) {
	return e.Push(ctx, "", true)
}

func (e *Engine) push(ctx context.Context, dir string, deep bool) error {
	local, err := e.c.Local.List(dir)
	if err != nil {
		return err
	}
	for _, l := range local {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		rel := join(dir, l.Name)
		if Ignored(l.Name, l.Dir) {
			continue
		}
		if e.claims.isHeld(e.c.Now(), rel) || e.beingDeleted(rel) {
			e.again.Store(true)
			continue
		}
		rec, known := e.c.Store.Get(rel)
		if l.Dir {
			if !e.c.ReadOnly && (l.State == StateNew || !known) {
				if err := e.claimed(ctx, rel, func() error { return e.pushDir(ctx, rel) }); err != nil {
					e.result(rel, err)
					continue
				}
				e.result(rel, nil)
			}
			rec, _ = e.c.Store.Get(rel)
			// A folder never opened has nothing of ours in it, and listing
			// it would download its listing. A new one is always walked.
			if l.State == StateNew || deep && rec.Listed {
				if err := e.push(ctx, rel, true); err != nil && !errors.Is(err, os.ErrNotExist) {
					e.result(rel, err)
				}
			}
			continue
		}
		if l.State == StateSynced && l.Pin == PinDefault && known {
			continue
		}
		err := e.claimed(ctx, rel, func() error { return e.pushItem(ctx, rel) })
		if errors.Is(err, errConflicted) {
			// Show the server's version under the original name.
			err = e.Pull(ctx, dir)
		}
		e.result(rel, err)
	}
	return nil
}

func (e *Engine) claimed(ctx context.Context, rel string, f func() error) error {
	release, err := e.claims.acquire(ctx, rel)
	if err != nil {
		return err
	}
	defer release()
	return f()
}

// pushItem handles one file, looking at it again now that it is claimed.
func (e *Engine) pushItem(ctx context.Context, rel string) error {
	l, ok, err := e.c.Local.Stat(rel)
	if err != nil || !ok || l.Dir || e.claims.isHeld(e.c.Now(), rel) {
		return err
	}
	rec, known := e.c.Store.Get(rel)
	// Without a record there's no knowing the server has this version, so
	// its local copy is never released.
	if err := e.applyPin(rel, l, known); err != nil {
		return err
	}
	if l.State == StateSynced {
		if known {
			return nil
		}
		// In sync but unknown: renamed while we weren't running, or the
		// records were lost.
		if !l.HasData {
			return e.dropIfNowhere(ctx, rel)
		}
		if !l.OnDisk {
			return nil
		}
	}
	if e.c.ReadOnly {
		return nil
	}
	return e.pushFile(ctx, rel, l, rec, known && !rec.Dir)
}

// dropIfNowhere removes a placeholder with no content that the server has
// nothing for: it can never be opened, and the file it stood for is under
// another name, where a pull shows it.
func (e *Engine) dropIfNowhere(ctx context.Context, rel string) error {
	r, err := e.stat(ctx, rel)
	if err != nil || r != nil {
		return err // there: the next pull records it
	}
	return e.c.Local.Evict(rel)
}

func (e *Engine) applyPin(rel string, l Entry, known bool) error {
	switch {
	case l.Pin == PinKeep && !l.OnDisk:
		return e.c.Local.Download(rel)
	case l.Pin == PinOnline && l.HasData && l.State == StateSynced && known:
		return e.c.Local.Release(rel)
	}
	return nil
}

func (e *Engine) pushDir(ctx context.Context, rel string) error {
	// The listing that found it may be old: it can have been renamed or
	// deleted while something else uploaded.
	l, ok, err := e.c.Local.Stat(rel)
	if err != nil || !ok || !l.Dir || e.claims.isHeld(e.c.Now(), rel) {
		return err
	}
	if _, known := e.c.Store.Get(rel); known && l.State != StateNew {
		return nil
	}
	r, err := e.stat(ctx, rel)
	if err != nil {
		return err
	}
	if r != nil && !r.dir {
		return fmt.Errorf("the server has a file called %q where this computer has a folder", rel)
	}
	fresh := r == nil
	if fresh {
		if err := operations.Mkdir(ctx, e.c.Fs, e.remotePath(rel)); err != nil {
			return err
		}
	}
	if err := e.c.Local.CommitDir(rel); err != nil {
		return err
	}
	e.gen.Add(1)
	// A folder that already existed on the server needs a pull to show what
	// else is in it; marking it listed makes that happen.
	e.c.Store.Put(rel, Record{Dir: true, Listed: true})
	return nil
}

// pushFile uploads one changed file. base is what the server had when this
// computer's copy was last in step with it.
func (e *Engine) pushFile(ctx context.Context, rel string, l Entry, base Record, hasBase bool) error {
	if wait := e.c.Settle - e.c.Now().Sub(l.ModTime); e.c.Settle > 0 && wait > 0 && wait <= e.c.Settle {
		e.again.Store(true)
		return nil
	}
	e.pending.Add(1)
	defer e.pending.Add(-1)

	if l.State == StateModified && !l.OnDisk {
		// Partly downloaded and then written to: fetch the rest first.
		if err := e.c.Local.Download(rel); err != nil {
			return err
		}
	}
	r, err := e.stat(ctx, rel)
	if err != nil {
		return err
	}
	switch {
	case r == nil: // new, or removed on the server: the local edit wins
	case r.dir:
		return fmt.Errorf("the server has a folder called %q where this computer has a file", rel)
	case hasBase && samePrint(base.Print, e.print(ctx, r.obj)): // only changed here
	default:
		same, err := e.sameContent(ctx, rel, r)
		if err != nil {
			return err
		}
		if same != nil {
			if err := e.c.Local.Commit(rel, *same); err != nil {
				return err
			}
			e.c.Store.Put(rel, Record{Print: e.print(ctx, r.obj)})
			return nil
		}
		return e.conflict(ctx, rel)
	}
	remote := e.remotePath(rel)
	if r != nil {
		remote = r.obj.Remote() // keep the server's capital letters
	}
	return e.upload(ctx, rel, remote, r)
}

// sameContent returns the local file's stamp if it provably matches the
// server's copy (size and a checksum, or size and time when the server has
// no checksum).
func (e *Engine) sameContent(ctx context.Context, rel string, r *remoteItem) (*Stamp, error) {
	src, err := e.c.Local.Open(rel)
	if err != nil {
		return nil, err
	}
	defer func() { _ = src.Close() }()
	if src.Size != r.size {
		return nil, nil
	}
	match, checked, err := hashMatches(ctx, src, r.obj)
	if err != nil {
		return nil, err
	}
	if checked && !match {
		return nil, nil
	}
	if !checked && (e.c.Fs.Precision() == fs.ModTimeNotSupported || !sameTime(src.ModTime, r.mod, e.c.Fs.Precision())) {
		return nil, nil
	}
	return &src.Stamp, nil
}

// conflict keeps both versions: this computer's under a new name (uploaded),
// the server's under the original name (shown by the next pull).
func (e *Engine) conflict(ctx context.Context, rel string) error {
	dir, name := parent(rel), path.Base(rel)
	ext := path.Ext(name)
	if ext == name {
		ext = ""
	}
	stem := strings.TrimSuffix(name, ext)
	stamp := e.c.Now().Format("2006-01-02 15.04")
	var aside string
	for i := 1; ; i++ {
		n := ""
		if i > 1 {
			n = fmt.Sprintf(" %d", i)
		}
		aside = fmt.Sprintf("%s (conflict, %s %s%s)%s", stem, e.c.Device, stamp, n, ext)
		_, exists, err := e.c.Local.Stat(join(dir, aside))
		if err != nil {
			return err
		}
		r, err := e.stat(ctx, join(dir, aside))
		if err != nil {
			return err
		}
		if !exists && r == nil {
			break
		}
		if i > 50 {
			return errors.New("too many conflict copies")
		}
	}
	if err := e.c.Local.MoveAside(rel, aside); err != nil {
		return err
	}
	e.c.Store.Forget(rel)
	e.c.Logf("%q changed here and on the server: kept this computer's copy as %q", rel, aside)
	if err := e.upload(ctx, join(dir, aside), e.remotePath(join(dir, aside)), nil); err != nil {
		e.result(join(dir, aside), err)
	}
	e.again.Store(true)
	return errConflicted
}

// ---- Explorer's deletes and renames ----

// Delete removes an item from the server because someone deleted it here.
// An error refuses the delete, so the item stays.
func (e *Engine) Delete(ctx context.Context, rel string, isDir bool) (err error) {
	release, err := e.claims.acquire(ctx, rel)
	if err != nil {
		return err
	}
	defer release()
	if err := e.lock(ctx); err != nil {
		return err
	}
	defer e.unlock()
	defer func() {
		if err == nil {
			e.gen.Add(1)
			// Windows removes the item after we agree; until it says it
			// has, it must not be mistaken for something new.
			e.claims.set(e.claims.pending, e.c.Now().Add(completionWindow), rel)
		}
		_ = e.c.Store.Save()
	}()
	return e.deleteNow(ctx, rel, isDir, "")
}

// deleteNow removes rel from the server. version, if given, is the only file
// version that may go. The caller holds the claim and the lock.
func (e *Engine) deleteNow(ctx context.Context, rel string, isDir bool, version string) error {
	if Ignored(path.Base(rel), isDir) {
		return nil
	}
	rec, known := e.c.Store.Get(rel)
	r, err := e.stat(ctx, rel)
	if err != nil {
		return err
	}
	if r == nil && known && !rec.Dir {
		// Some servers take a moment to list what was just written.
		if r, err = e.byName(ctx, rel); err != nil {
			return err
		}
	}
	if r == nil {
		e.c.Store.Forget(rel)
		return nil
	}
	if e.c.ReadOnly {
		return ErrReadOnly
	}
	if r.dir != isDir {
		return ErrRemoteChanged
	}
	if isDir {
		// Never a recursive delete. Explorer removes the contents first, one
		// by one; whatever is left is something nobody saw here.
		items, err := e.c.Fs.List(ctx, e.remotePath(rel))
		if err != nil && !errors.Is(err, fs.ErrorDirNotFound) {
			return err
		}
		if onlyJunk(items) {
			// Clutter the folder view hides must not stop the delete.
			for _, it := range items {
				if err := operations.DeleteFile(ctx, it.(fs.Object)); err != nil {
					return err
				}
			}
		} else if len(items) > 0 {
			e.again.Store(true)
			return ErrNotEmpty
		}
		if err := operations.Rmdir(ctx, e.c.Fs, e.remotePath(rel)); err != nil && !errors.Is(err, fs.ErrorDirNotFound) {
			return err
		}
		e.c.Store.Forget(rel)
		return nil
	}
	if !known || !samePrint(rec.Print, e.print(ctx, r.obj)) || version != "" && !samePrint(version, e.print(ctx, r.obj)) {
		return ErrRemoteChanged
	}
	if e.c.KeepDeleted {
		err = e.keep(ctx, r.obj, r.obj.Remote())
	} else {
		err = operations.DeleteFile(ctx, r.obj)
	}
	if err != nil {
		return err
	}
	e.c.Store.Forget(rel)
	return nil
}

// Rename moves an item on the server because someone renamed or moved it
// within the folder. An error refuses it.
func (e *Engine) Rename(ctx context.Context, from, to string, isDir bool) (err error) {
	release, err := e.claims.acquire(ctx, from, to)
	if err != nil {
		return err
	}
	defer release()
	if err := e.lock(ctx); err != nil {
		return err
	}
	defer e.unlock()
	// An editor moving the original file out of the way before saving. A
	// folder renamed that way is just renamed.
	saving := !isDir && savingAside(from, to) && !Ignored(path.Base(from), false)
	defer func() {
		if err == nil {
			e.gen.Add(1)
			e.failMu.Lock()
			delete(e.aside, to) // something took the original's place
			if saving {
				if _, tracked := e.c.Store.Get(from); tracked {
					e.aside[from] = abandoned{to: to, deadline: e.c.Now().Add(saveWindow)}
				}
			}
			e.failMu.Unlock()
			if saving {
				e.claims.set(e.claims.saving, e.c.Now().Add(saveWindow), from)
			} else {
				e.claims.clear(e.claims.saving, to) // the save has landed
				e.claims.set(e.claims.pending, e.c.Now().Add(completionWindow), from, to)
			}
		}
		_ = e.c.Store.Save()
	}()

	// Deletes that have already happened here, at either end, go first: the
	// move must neither carry a deleted item along nor run into one. This is
	// also where deletes of what is merely being moved are forgotten.
	if err := e.settleDeletes(ctx, from); err != nil {
		return err
	}
	if err := e.settleDeletes(ctx, to); err != nil {
		return err
	}

	if saving {
		// The server keeps the original, and its record stays, so the new
		// version uploads as an ordinary edit.
		return nil
	}
	if Ignored(path.Base(from), isDir) {
		e.c.Store.Forget(from)
		return nil // never uploaded; Push picks it up under the new name
	}
	rec, known := e.c.Store.Get(from)
	if !known {
		// Nothing here is known to have come from the server under this
		// name. A file made here and not uploaded yet is free to move, and
		// the server's namesake stays where it is.
		l, ok, err := e.c.Local.Stat(from)
		if err != nil {
			return err
		}
		if ok && l.State != StateNew {
			// It stands for something on the server but the record isn't
			// there (yet): moving only this side would silently undo.
			r, err := e.stat(ctx, from)
			if err != nil {
				return err
			}
			if r != nil {
				return ErrRemoteChanged
			}
		}
		e.c.Store.Move(from, to)
		return nil
	}
	if Ignored(path.Base(to), isDir) {
		// The server would have a file no drive shows.
		return ErrUnsyncedName
	}
	src, err := e.stat(ctx, from)
	if err != nil {
		return err
	}
	if src == nil && !rec.Dir {
		if src, err = e.byName(ctx, from); err != nil {
			return err
		}
	}
	if src == nil {
		e.c.Store.Move(from, to)
		return nil
	}
	if e.c.ReadOnly {
		return ErrReadOnly
	}
	if src.dir != isDir {
		return ErrRemoteChanged
	}
	// Only the version this computer has may be moved: its placeholder
	// would otherwise be given another version's identity, and later edits
	// or downloads would mix the two.
	if !isDir && !samePrint(rec.Print, e.print(ctx, src.obj)) {
		return ErrRemoteChanged
	}
	caseOnly := fold(from) == fold(to)
	var dst *remoteItem
	if !caseOnly {
		if dst, err = e.stat(ctx, to); err != nil {
			return err
		}
	}
	if isDir {
		if dst != nil {
			return ErrExists
		}
		move := operations.DirMove
		if caseOnly {
			move = operations.DirMoveCaseInsensitive
		}
		// What is inside keeps its records, so anything changed on the
		// server is still noticed.
		if err := move(ctx, e.c.Fs, e.remotePath(from), e.remotePath(to)); err != nil {
			return err
		}
		e.c.Store.Move(from, to)
		return nil
	}
	var old fs.Object
	if dst != nil {
		// Replacing a file is only allowed for the version seen here.
		other, seen := e.c.Store.Get(to)
		if dst.dir || !seen || !samePrint(other.Print, e.print(ctx, dst.obj)) {
			return ErrExists
		}
		old = dst.obj
	}
	var moved fs.Object
	if caseOnly {
		moved, err = e.renameCase(ctx, src.obj, e.remotePath(to))
	} else {
		var discard func(context.Context, fs.Object, string) error
		if e.c.KeepDeleted {
			// Replacing a file deletes it, as far as its owner knows.
			discard = e.keep
		}
		moved, err = e.replace(ctx, src.obj, e.remotePath(to), old, discard)
	}
	if err != nil {
		return err
	}
	e.c.Store.Move(from, to)
	e.c.Store.Put(to, Record{Print: e.print(ctx, e.settled(ctx, moved))})
	return nil
}

// byName asks the server for one file directly: (nil, nil) if it isn't there.
func (e *Engine) byName(ctx context.Context, rel string) (*remoteItem, error) {
	o, err := e.c.Fs.NewObject(ctx, e.remotePath(rel))
	if errors.Is(err, fs.ErrorObjectNotFound) || errors.Is(err, fs.ErrorDirNotFound) || errors.Is(err, fs.ErrorIsDir) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &remoteItem{name: path.Base(rel), size: o.Size(), mod: o.ModTime(ctx), obj: o}, nil
}

func onlyJunk(items fs.DirEntries) bool {
	for _, it := range items {
		if _, file := it.(fs.Object); !file || !junk(strings.ToLower(path.Base(it.Remote()))) {
			return false
		}
	}
	return len(items) > 0
}

// Settled is called when Windows has finished a delete or rename.
func (e *Engine) Settled(rels ...string) { e.claims.clear(e.claims.pending, rels...) }

// leaveAlone reports whether a listing must not touch rel right now.
func (e *Engine) leaveAlone(rel string) bool {
	return e.claims.claimed(rel) || e.claims.isHeld(e.c.Now(), rel) || e.beingDeleted(rel)
}

// Opened reports whether a folder has been listed here.
func (e *Engine) Opened(dir string) bool {
	r, ok := e.c.Store.Get(dir)
	return ok && r.Dir && r.Listed
}

// Unconfirmed reports whether something missing from one listing is waiting
// for a second.
func (e *Engine) Unconfirmed() bool {
	e.mu <- struct{}{}
	defer e.unlock()
	return len(e.missing) > 0
}

// MarkOpened records that a folder is being shown, before it is: if the app
// stops before Populated, the folder is still synced.
func (e *Engine) MarkOpened(dir string) error {
	e.c.Store.Put(dir, Record{Dir: true, Listed: true})
	return e.c.Store.Save()
}

// Reopen is for a drive folder that has things in it but no records (a lost
// or damaged file): Windows won't ask for its root again.
func (e *Engine) Reopen() error {
	if e.Opened("") {
		return nil
	}
	items, err := e.c.Local.List("")
	if err != nil || len(items) == 0 {
		return err
	}
	return e.MarkOpened("")
}

// ---- downloads ----

// object finds a file to download: directly when the remote knows it by that
// name, by listing its folder when only the capital letters differ.
func (e *Engine) object(ctx context.Context, rel string) (fs.Object, error) {
	obj, err := e.c.Fs.NewObject(ctx, e.remotePath(rel))
	if err == nil {
		return obj, nil
	}
	r, serr := e.stat(ctx, rel)
	if serr != nil {
		return nil, serr
	}
	if r == nil || r.dir {
		return nil, fs.ErrorObjectNotFound
	}
	return r.obj, nil
}

// Fetch streams part of a file. write receives consecutive chunks, each a
// multiple of align bytes long except the one that ends the file.
func (e *Engine) Fetch(ctx context.Context, rel string, fileSize, offset, length int64, align, chunk int, write func(off int64, b []byte) error) (err error) {
	// Deliberately without e.mu: reading must not wait for an upload.
	rec, known := e.c.Store.Get(rel)
	obj, err := e.object(ctx, rel)
	if err != nil {
		e.again.Store(true)
		return err
	}
	if known && !samePrint(rec.Print, e.print(ctx, obj)) {
		// The placeholder describes another version; mixing them would
		// corrupt the file.
		return ErrStale
	}
	size := obj.Size()
	// With a record, the version has been checked, and the file here may
	// have been appended to. Without one the size is all there is to go on.
	if !known && fileSize >= 0 && size != fileSize || length >= 0 && offset+length > size {
		// Another version than the placeholder being filled.
		return ErrStale
	}
	start := offset - offset%int64(align)
	end := offset + length
	if rem := end % int64(align); rem != 0 {
		end += int64(align) - rem
	}
	if length < 0 || end > size {
		end = size
	}
	if start >= end {
		return nil
	}
	stream, err := operations.Open(ctx, obj, &fs.RangeOption{Start: start, End: end - 1})
	if err != nil {
		return err
	}
	// Counted like any rclone transfer, which is what applies the
	// bandwidth limit.
	tr := accounting.Stats(ctx).NewTransferRemoteSize(obj.Remote(), end-start, e.c.Fs, nil)
	in := tr.Account(ctx, stream)
	defer func() {
		_ = in.Close()
		tr.Done(ctx, err)
	}()
	chunk -= chunk % align
	buf := make([]byte, chunk)
	for pos := start; pos < end; {
		n := int(min(int64(chunk), end-pos))
		if _, err := io.ReadFull(in, buf[:n]); err != nil {
			return fmt.Errorf("downloading %q: %w", rel, err)
		}
		if err := write(pos, buf[:n]); err != nil {
			return err
		}
		pos += int64(n)
	}
	return nil
}
