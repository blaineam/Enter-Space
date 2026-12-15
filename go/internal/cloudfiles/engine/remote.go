package engine

import (
	"context"
	"errors"
	"fmt"
	"io"
	"path"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/accounting"
	"github.com/rclone/rclone/fs/hash"
	"github.com/rclone/rclone/fs/object"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/lib/random"
)

// Everything here changes files on the server. None of it may leave the only
// copy of something deleted or hidden when a step fails.

// print is how a version of a server file is recognised: size, time, and a
// checksum where reading it is cheap. The time is included even when the
// server can't store ours: the one it reports still changes with the file.
// (Drives are opened with rclone's use_server_modtime, so remotes where our
// own time is slow to read answer from the listing instead of dropping it.)
// Compare prints with samePrint, never as strings.
func (e *Engine) print(ctx context.Context, o fs.Object) string {
	sum := ""
	f := o.Fs()
	if !f.Features().SlowHash {
		if ht := f.Hashes().GetOne(); ht != hash.None {
			sum, _ = o.Hash(ctx, ht)
		}
	}
	return fmt.Sprintf("%d,%d,%s", o.Size(), o.ModTime(ctx).UnixNano(), sum)
}

// samePrint reports whether two prints are of the same version. A listing and
// a direct question about one file don't always agree on the time: S3 lists
// milliseconds and answers whole seconds. So a checksum both have settles it;
// otherwise two times less than a second apart match only if one of them is a
// whole second. Two different finer times are two versions.
func samePrint(a, b string) bool {
	if a == b {
		return true
	}
	x, y := strings.SplitN(a, ",", 3), strings.SplitN(b, ",", 3)
	if len(x) != 3 || len(y) != 3 || x[0] != y[0] {
		return false
	}
	if x[2] != "" && y[2] != "" {
		return x[2] == y[2]
	}
	t, err1 := strconv.ParseInt(x[1], 10, 64)
	u, err2 := strconv.ParseInt(y[1], 10, 64)
	if err1 != nil || err2 != nil {
		return false
	}
	d := time.Duration(t - u)
	if d == 0 {
		return true
	}
	whole := t%int64(time.Second) == 0 || u%int64(time.Second) == 0
	return whole && d < time.Second && d > -time.Second
}

// settled is the server's own account of a file just written: some backends
// hand back an object carrying our time rather than theirs. It is only used
// if it is evidently the same version, not another computer's write since: by
// checksum where there is one, by time where there isn't.
func (e *Engine) settled(ctx context.Context, written fs.Object) fs.Object {
	o, err := e.c.Fs.NewObject(ctx, written.Remote())
	if err != nil || o.Size() != written.Size() {
		return written
	}
	if ht := e.c.Fs.Hashes().GetOne(); ht != hash.None && !e.c.Fs.Features().SlowHash {
		a, aerr := written.Hash(ctx, ht)
		b, berr := o.Hash(ctx, ht)
		if aerr == nil && berr == nil && a != "" && b != "" {
			if a == b {
				return o
			}
			return written
		}
	}
	if samePrint(e.print(ctx, written), e.print(ctx, o)) {
		return o
	}
	return written
}

// finishWithin bounds work that carries on after Windows stops waiting.
const finishWithin = 10 * time.Minute

// move renames a server file to a name nothing else has.
func (e *Engine) move(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
	o, err := operations.Move(ctx, e.c.Fs, nil, remote, src)
	if err != nil {
		return nil, err
	}
	if o == nil {
		return e.c.Fs.NewObject(ctx, remote)
	}
	return o, nil
}

// look asks what is at a name. free is true only when the server says there
// is nothing: not knowing isn't the same.
func (e *Engine) look(ctx context.Context, remote string) (o fs.Object, free bool) {
	o, err := e.c.Fs.NewObject(ctx, remote)
	if err == nil {
		return o, false
	}
	return nil, errors.Is(err, fs.ErrorObjectNotFound) || errors.Is(err, fs.ErrorDirNotFound)
}

// tryMove is move for when an error may not mean nothing happened (the reply
// can be lost). It reports success if the file is evidently at the new name.
func (e *Engine) tryMove(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
	from, size := src.Remote(), src.Size()
	o, err := e.move(ctx, src, remote)
	if err == nil {
		return o, nil
	}
	if _, gone := e.look(ctx, from); gone {
		if there, _ := e.look(ctx, remote); there != nil && there.Size() == size {
			return there, nil
		}
	}
	return nil, err
}

// putBack returns a set-aside file to its name, but only if nothing is there:
// moving it onto something could destroy that.
func (e *Engine) putBack(ctx context.Context, aside fs.Object, name string) bool {
	if _, free := e.look(ctx, name); !free {
		return false
	}
	_, err := e.tryMove(ctx, aside, name)
	return err == nil
}

// spare makes a name next to remote, for a file that is briefly set aside.
// It is an ordinary visible name: if the app dies at the wrong moment the
// file is there to be seen.
func spare(remote, why string) string {
	dir, name := path.Split(remote)
	ext := path.Ext(name)
	if ext == name || len(ext) > 20 {
		ext = ""
	}
	return fmt.Sprintf("%s%s (%s %s)%s", dir, shorten(strings.TrimSuffix(name, ext), 180), why, random.String(6), ext)
}

// shorten cuts a name to at most n bytes, between characters, so that adding
// to it doesn't make one the server refuses.
func shorten(name string, n int) string {
	if len(name) <= n {
		return name
	}
	for n > 0 && !utf8.RuneStart(name[n]) {
		n--
	}
	return name[:n]
}

// replace moves src to remote in place of old. rclone's own move deletes the
// destination first, so a failed move would leave neither. discard, if given,
// is handed the replaced file and the name it had, instead of it being
// deleted.
func (e *Engine) replace(ctx context.Context, src fs.Object, remote string, old fs.Object, discard func(context.Context, fs.Object, string) error) (fs.Object, error) {
	if old == nil {
		return e.move(ctx, src, remote)
	}
	// Once started, see it through even if Windows stops waiting.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), finishWithin)
	defer cancel()
	oldName := old.Remote()
	asideName := spare(oldName, "previous version")
	aside, err := e.tryMove(ctx, old, asideName)
	if err != nil {
		return nil, err
	}
	moved, err := e.tryMove(ctx, src, remote)
	if err != nil {
		if !e.putBack(ctx, aside, oldName) {
			return nil, fmt.Errorf("%w; the old version is on the server as %q", err, aside.Remote())
		}
		return nil, err
	}
	if discard != nil {
		err = discard(ctx, aside, oldName)
	} else {
		err = operations.DeleteFile(ctx, aside)
	}
	if err != nil {
		e.c.Logf("the previous version of %q is still on the server as %q: %v", remote, aside.Remote(), err)
	}
	return moved, nil
}

// renameCase changes only the capitals of a name, in two steps for servers
// that think both names are the same file.
func (e *Engine) renameCase(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), finishWithin)
	defer cancel()
	oldName := src.Remote()
	tmp, err := e.tryMove(ctx, src, spare(remote, "renaming"))
	if err != nil {
		return nil, err
	}
	moved, err := e.tryMove(ctx, tmp, remote)
	if err != nil {
		if !e.putBack(ctx, tmp, oldName) {
			return nil, fmt.Errorf("%w; the file is on the server as %q", err, tmp.Remote())
		}
		return nil, err
	}
	return moved, nil
}

// errRewritten: the server holds something other than what was sent.
var errRewritten = errors.New("the server stored something different from what was sent (some services change files they receive); this PC's copy is kept")

// send uploads in to target, replacing existing if given. It reports whether
// the result matches what was sent, and never deletes anything: rclone's
// upload helper removes the destination when the check fails, which for an
// overwrite is the user's file.
func (e *Engine) send(ctx context.Context, in io.Reader, target string, src Source, existing fs.Object) (obj fs.Object, matches bool, err error) {
	tr := accounting.Stats(ctx).NewTransferRemoteSize(target, src.Size, nil, e.c.Fs)
	defer func() { tr.Done(ctx, err) }()

	ht := e.c.Fs.Hashes().GetOne()
	var sums *hash.MultiHasher
	var options []fs.OpenOption
	if ht != hash.None {
		set := hash.NewHashSet(ht)
		if sums, err = hash.NewMultiHasherTypes(set); err != nil {
			return nil, false, err
		}
		in = io.TeeReader(in, sums)
		options = append(options, &fs.HashesOption{Hashes: set})
	}
	body := tr.Account(ctx, io.NopCloser(in))
	info := object.NewStaticObjectInfo(target, src.ModTime, src.Size, true, nil, e.c.Fs)
	if existing != nil {
		err = existing.Update(ctx, body, info, options...)
		obj = existing
	} else {
		obj, err = e.c.Fs.Put(ctx, body, info, options...)
	}
	if err != nil {
		return nil, false, err
	}
	if obj == nil {
		return nil, false, errors.New("the server didn't confirm the upload")
	}
	matches = obj.Size() < 0 || obj.Size() == src.Size
	if matches && sums != nil {
		want, werr := sums.SumString(ht, false)
		got, gerr := obj.Hash(ctx, ht)
		matches = werr != nil || gerr != nil || got == "" || want == got
	}
	return obj, matches, nil
}

func (e *Engine) upload(ctx context.Context, rel, remote string, existing *remoteItem) error {
	src, err := e.c.Local.Open(rel)
	if err != nil {
		return err
	}
	closed := false
	closeSrc := func() {
		if !closed {
			closed = true
			_ = src.Close()
		}
	}
	defer closeSrc()
	if e.wasRejected(rel, src.Stamp) {
		return errRewritten // sending the same bytes again changes nothing
	}

	var old fs.Object
	if existing != nil {
		old = existing.obj
	}
	// Where a half-sent file would be visible, send it under a temporary
	// name so an interrupted upload can't damage the old copy.
	feats := e.c.Fs.Features()
	viaTemp := feats.PartialUploads && feats.Move != nil

	var obj fs.Object
	var matches bool
	if viaTemp {
		dir, name := path.Split(remote)
		target := dir + shorten(name, 200) + "." + random.String(6) + partSuffix
		obj, matches, err = e.send(ctx, src, target, src, nil)
		if err == nil && !matches {
			err = errors.New("the upload arrived damaged")
		}
		if err == nil {
			obj, err = e.replace(ctx, obj, remote, old, nil)
		}
		if err != nil {
			// Only ever the temporary file.
			if tmp, terr := e.c.Fs.NewObject(context.WithoutCancel(ctx), target); terr == nil {
				_ = tmp.Remove(context.WithoutCancel(ctx))
			}
			return err
		}
	} else {
		obj, matches, err = e.send(ctx, src, remote, src, old)
		if err != nil {
			return err
		}
	}
	e.gen.Add(1)
	// The record is what the server now has, even if the file changed again
	// here: otherwise the next upload would look like a conflict.
	e.c.Store.Put(rel, Record{Print: e.print(ctx, e.settled(ctx, obj))})
	if err := e.c.Store.Save(); err != nil {
		return err
	}
	if !matches {
		// Not marked synced, so nothing here is replaced or released.
		e.reject(rel, src.Stamp)
		return errRewritten
	}
	stamp := src.Stamp
	closeSrc()
	return e.c.Local.Commit(rel, stamp)
}
