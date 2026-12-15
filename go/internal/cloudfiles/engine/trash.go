package engine

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/fs/walk"
	"github.com/rclone/rclone/lib/random"
)

// Deleted files are kept on the server. Windows can't be relied on to say
// whether a delete was meant to be permanent: once File Explorer knows the
// drive, "send to Recycle Bin" for a file that was never downloaded looks like
// any other delete and nothing reaches the Recycle Bin. So the file is moved
// into a hidden folder instead, and only emptying that folder destroys it.
//
//	.enterspace/trash/2026-11-30_k3J9aQ/path/it/had.txt
//
// Where the drive is a whole account of buckets, each bucket has its own, so
// that nothing has to be moved between buckets.

const (
	trashRoot = ".enterspace/trash"
	dayFormat = "2006-01-02"
	// maxListed bounds what is shown at once.
	maxListed = 2000
)

// CanKeepDeleted reports whether the server can move or copy a file itself.
// (A server that then turns a particular copy down makes rclone send the file
// through this computer.)
func CanKeepDeleted(f fs.Fs) bool { return operations.CanServerSideMove(f) }

// bucketTop reports a drive whose top-level folders are buckets. Wrappers such
// as crypt pass the flag on but hold ordinary folders as far as paths go.
func bucketTop(f fs.Fs) bool {
	ft := f.Features()
	return ft.BucketBased && ft.UnWrap == nil && f.Root() == ""
}

// NewTrashID makes a Config.TrashID.
func NewTrashID() string { return random.String(6) }

var trashIDName = regexp.MustCompile(`^[0-9A-Za-z]{6}$`)

// ValidTrashID reports whether id can be used as one.
func ValidTrashID(id string) bool { return trashIDName.MatchString(id) }

// attempt is a move into the trash that failed, to be tried at the same place
// again: otherwise every retry could leave another copy behind.
type attempt struct{ target, print, day string }

// keep moves a server file into the trash, filed as if it were at remote (the
// name it had). The caller holds the lock. Any error leaves the file where it
// was: it is never deleted instead.
func (e *Engine) keep(ctx context.Context, o fs.Object, remote string) error {
	top, rest := "", remote
	if bucketTop(e.c.Fs) {
		if b, r, ok := strings.Cut(remote, "/"); ok {
			top, rest = b+"/", r
		}
	}
	version := e.print(ctx, o)
	day := e.c.Now().Format(dayFormat)
	target := ""
	// Only within the day: the folder's date is when it expires from.
	if a, ok := e.tried[remote]; ok && a.print == version && a.day == day {
		target = a.target
	} else {
		for n := 1; target == ""; n++ {
			if n > 100 {
				return fmt.Errorf("couldn't find a free name in Deleted files for %q", remote)
			}
			batch := day + "_" + e.trashID
			switch {
			case n > 10:
				// Many of one name today: stop counting up.
				batch += "~" + strconv.Itoa(1000+rand.IntN(1_000_000_000))
			case n > 1:
				batch += "~" + strconv.Itoa(n)
			}
			name := top + trashRoot + "/" + batch + "/" + rest
			taken, err := e.taken(ctx, name)
			if err != nil {
				return err
			}
			if !taken {
				target = name
			}
		}
	}
	if _, err := e.tryMove(ctx, o, target); err != nil {
		e.tried[remote] = attempt{target: target, print: version, day: day}
		return fmt.Errorf("the server couldn't move it to Deleted files: %w", err)
	}
	delete(e.tried, remote)
	return nil
}

// taken asks whether anything has a name. Not knowing is an error.
func (e *Engine) taken(ctx context.Context, remote string) (bool, error) {
	_, err := e.c.Fs.NewObject(ctx, remote)
	switch {
	case err == nil, errors.Is(err, fs.ErrorIsDir):
		return true, nil
	case errors.Is(err, fs.ErrorObjectNotFound), errors.Is(err, fs.ErrorDirNotFound):
		return false, nil
	}
	return false, err
}

// Deleted is one file in the trash.
type Deleted struct {
	// ID is where it is on the server.
	ID string `json:"id"`
	// Path is where it was, as the drive showed it.
	Path string `json:"path"`
	// Day it was deleted, as YYYY-MM-DD.
	Day  string `json:"day"`
	Size int64  `json:"size"`
}

// trashed is a Deleted with the parts used to restore and remove it.
type trashed struct {
	Deleted
	original string // the server path it had
	batch    string // the batch folder holding it
	owner    string // the trashID of the engine that made the batch
	obj      fs.Object
}

var trashName = regexp.MustCompile(`(?s)^((?:[^/]+/)?)\.enterspace/trash/(\d{4}-\d{2}-\d{2})_([0-9A-Za-z]{6}(?:~\d+)?)/(.+)$`)

// parseTrash takes apart the server path of a file in the trash. Everything
// that removes or restores goes through it, so nothing outside can be named.
func (e *Engine) parseTrash(remote string) (t trashed, ok bool) {
	m := trashName.FindStringSubmatch(remote)
	if m == nil {
		return t, false
	}
	top, day, id, rest := m[1], m[2], m[3], m[4]
	if top != "" && (!bucketTop(e.c.Fs) || top == "./" || top == "../") {
		return t, false
	}
	if _, err := time.Parse(dayFormat, day); err != nil {
		return t, false
	}
	for _, part := range strings.Split(rest, "/") {
		if part == "" || part == "." || part == ".." {
			return t, false
		}
	}
	parts := strings.Split(top+rest, "/")
	for i := range parts {
		parts[i] = e.c.Encoding.FromStandardName(parts[i])
	}
	return trashed{
		Deleted:  Deleted{ID: remote, Path: strings.Join(parts, "/"), Day: day},
		original: top + rest,
		owner:    id[:6],
		batch:    top + trashRoot + "/" + day + "_" + id,
	}, true
}

// walkTrash calls f for every file in the trash.
func (e *Engine) walkTrash(ctx context.Context, f func(trashed)) error {
	tops := []string{""}
	if bucketTop(e.c.Fs) {
		entries, err := e.c.Fs.List(ctx, "")
		if err != nil {
			return err
		}
		for _, en := range entries {
			if _, ok := en.(fs.Directory); ok {
				tops = append(tops, en.Remote()+"/")
			}
		}
	}
	for _, top := range tops {
		err := walk.ListR(ctx, e.c.Fs, top+trashRoot, true, -1, walk.ListObjects, func(entries fs.DirEntries) error {
			for _, en := range entries {
				o, ok := en.(fs.Object)
				if !ok {
					continue
				}
				if t, ok := e.parseTrash(o.Remote()); ok {
					t.Size, t.obj = o.Size(), o
					f(t)
				}
			}
			return nil
		})
		if err != nil && !errors.Is(err, fs.ErrorDirNotFound) {
			return err
		}
	}
	return nil
}

// DeletedFiles lists the trash, latest first. total counts all of it, however
// many are returned.
func (e *Engine) DeletedFiles(ctx context.Context) (files []Deleted, total int, bytes int64, err error) {
	err = e.walkTrash(ctx, func(t trashed) {
		files = append(files, t.Deleted)
		if t.Size > 0 {
			bytes += t.Size
		}
	})
	if err != nil {
		return nil, 0, 0, err
	}
	sort.Slice(files, func(i, j int) bool {
		if files[i].Day != files[j].Day {
			return files[i].Day > files[j].Day
		}
		return files[i].Path < files[j].Path
	})
	total = len(files)
	if total > maxListed {
		files = files[:maxListed]
	}
	return files, total, bytes, nil
}

// Restore moves a deleted file back where it was, or beside it under another
// name if something has that name now. It returns the path it was given.
func (e *Engine) Restore(ctx context.Context, id string) (string, error) {
	t, ok := e.parseTrash(id)
	if !ok {
		return "", errors.New("that isn't a deleted file")
	}
	if e.c.ReadOnly {
		return "", ErrReadOnly
	}
	e.trashMu.Lock()
	defer e.trashMu.Unlock()
	dir, name := path.Split(t.original)
	ext := path.Ext(name)
	if ext == name || len(ext) > 20 {
		ext = ""
	}
	target := t.original
	for range 10 {
		done, err := e.restoreTo(ctx, id, target)
		if err != nil {
			return "", err
		}
		if done {
			return e.localName(target), nil
		}
		target = dir + shorten(strings.TrimSuffix(name, ext), 180) + " (restored " + random.String(4) + ")" + ext
	}
	return "", fmt.Errorf("couldn't find a free name to restore %q to", t.Path)
}

// restoreTo moves the deleted file to target, unless something has that name.
// It claims the name first: an upload to it may have found it free and still
// be sending, and would then replace what was restored.
func (e *Engine) restoreTo(ctx context.Context, id, target string) (bool, error) {
	rel := e.localName(target)
	release, err := e.claims.acquire(ctx, rel)
	if err != nil {
		return false, err
	}
	defer release()
	if err := e.lock(ctx); err != nil {
		return false, err
	}
	defer e.unlock()
	o, err := e.c.Fs.NewObject(ctx, id)
	if err != nil {
		return false, fmt.Errorf("it is no longer in Deleted files: %w", err)
	}
	// As the drive sees it (a name differing only in capitals would hide
	// one of the two), and exactly as the server is asked.
	shown, err := e.stat(ctx, rel)
	if err != nil || shown != nil {
		return false, err
	}
	if taken, err := e.taken(ctx, target); err != nil || taken {
		return false, err
	}
	if _, err := e.tryMove(ctx, o, target); err != nil {
		return false, err
	}
	e.gen.Add(1)
	return true, nil
}

// localName is a server path as the drive shows it.
func (e *Engine) localName(remote string) string {
	parts := strings.Split(remote, "/")
	for i := range parts {
		parts[i] = e.c.Encoding.FromStandardName(parts[i])
	}
	return strings.Join(parts, "/")
}

// EmptyTrash destroys everything in the trash, because someone asked for it.
func (e *Engine) EmptyTrash(ctx context.Context) (removed int, err error) {
	return e.destroy(ctx, func(trashed) bool { return true })
}

// Expire destroys what this drive on this computer deleted more than days
// days ago. The trash is on the server, where other computers keep files too,
// each for as long as its own user chose, so theirs are never touched.
func (e *Engine) Expire(ctx context.Context, days int) (removed int, err error) {
	if days <= 0 {
		return 0, nil
	}
	cutoff := e.c.Now().AddDate(0, 0, -days).Format(dayFormat)
	return e.destroy(ctx, func(t trashed) bool { return t.owner == e.trashID && t.Day < cutoff })
}

// destroy removes the deleted files that match. Only the files it has listed
// go, one by one, so one deleted while this runs is left alone.
func (e *Engine) destroy(ctx context.Context, match func(trashed) bool) (removed int, err error) {
	if e.c.ReadOnly {
		return 0, ErrReadOnly
	}
	e.trashMu.Lock()
	defer e.trashMu.Unlock()
	var doomed []trashed
	if err := e.walkTrash(ctx, func(t trashed) {
		if match(t) {
			doomed = append(doomed, t)
		}
	}); err != nil {
		return 0, err
	}
	today := e.c.Now().Format(dayFormat)
	batches := map[string]bool{}
	var failed error
	for _, t := range doomed {
		if err := ctx.Err(); err != nil {
			return removed, err
		}
		// Asked for again by its path: some servers delete by an identity
		// that follows a file another computer has since restored.
		o, err := e.c.Fs.NewObject(ctx, t.ID)
		if errors.Is(err, fs.ErrorObjectNotFound) || errors.Is(err, fs.ErrorDirNotFound) {
			continue
		}
		if err == nil {
			err = operations.DeleteFile(ctx, o)
		}
		if err != nil {
			failed = err
			continue
		}
		removed++
		// A folder made today may be receiving a file, and some servers
		// remove a folder with whatever has just arrived in it.
		if t.Day < today {
			batches[t.batch] = true
		}
	}
	for b := range batches {
		if err := e.lock(ctx); err != nil {
			return removed, err
		}
		// Removes only folders with nothing in them.
		err := operations.Rmdirs(ctx, e.c.Fs, b, false)
		e.unlock()
		if err != nil {
			e.c.Logf("tidying Deleted files: %v", err)
		}
	}
	return removed, failed
}
