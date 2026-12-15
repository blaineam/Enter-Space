package engine

import (
	"context"
	"errors"
	"path"
	"sort"
	"time"
)

// Windows asking whether something may be deleted is not the thing being
// deleted. To put a file in the Recycle Bin the shell first asks to delete it,
// takes that back ("undelete"), and then moves it; the move can still be
// refused. So a request is only approved here. The server is changed once the
// item has really gone from this computer and stayed gone. If anything goes
// wrong the server keeps it and it reappears.

// A queued delete is for one version of one item, and both are checked again
// at the moment the server is changed, while nothing else can touch the path.
const (
	// giveUp is how long an approved delete may take to happen (a program
	// can hold the file open) before it is taken not to be happening.
	giveUp = time.Minute
	// retryFor is how long a delete that has happened here is retried while
	// the server can't do it, before the item is left to reappear.
	retryFor   = 10 * time.Minute
	retryEvery = 10 * time.Second
)

type deletion struct {
	dir   bool
	asked time.Time
	order int
	// version is the server version that was seen when asked.
	version string
	// notBefore delays a retry.
	notBefore time.Time
}

// Deleting is Windows asking to delete rel. An error refuses.
func (e *Engine) Deleting(ctx context.Context, rel string, isDir bool) error {
	if !Ignored(path.Base(rel), isDir) {
		if err := e.mayDelete(ctx, rel, isDir); err != nil {
			return err
		}
	}
	rec, _ := e.c.Store.Get(rel)
	e.failMu.Lock()
	defer e.failMu.Unlock()
	e.deletes++
	e.deleting[rel] = deletion{dir: isDir, asked: e.c.Now(), order: e.deletes, version: rec.Print}
	return nil
}

func (e *Engine) mayDelete(ctx context.Context, rel string, isDir bool) error {
	rec, known := e.c.Store.Get(rel)
	r, err := e.stat(ctx, rel)
	if err != nil {
		return err // the server can't be asked: nothing may be removed
	}
	switch {
	case r == nil:
		return nil
	case e.c.ReadOnly:
		return ErrReadOnly
	case r.dir != isDir:
		return ErrRemoteChanged
	case !isDir && (!known || !samePrint(rec.Print, e.print(ctx, r.obj))):
		return ErrRemoteChanged
	}
	// Whether a folder is empty is only known when its turn comes, after
	// what is in it.
	return nil
}

// Undelete cancels approved deletes of rel and of anything in it: Windows
// took the request back.
func (e *Engine) Undelete(rel string) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	for p := range e.deleting {
		if under(p, rel) {
			delete(e.deleting, p)
		}
	}
}

// beingDeleted reports whether rel, or a folder it is in, awaits deletion.
func (e *Engine) beingDeleted(rel string) bool {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	for p := range e.deleting {
		if under(rel, p) {
			return true
		}
	}
	return false
}

// DeletesPending reports how many approved deletes haven't been settled.
func (e *Engine) DeletesPending() int {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	return len(e.deleting)
}

// queued lists the deletes under root ("" for all) that match, in the order
// asked: what is in a folder comes before the folder.
func (e *Engine) queued(root string, match func(deletion) bool) []string {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	var out []string
	for p, d := range e.deleting {
		if under(p, root) && match(d) {
			out = append(out, p)
		}
	}
	sort.Slice(out, func(i, j int) bool { return e.deleting[out[i]].order < e.deleting[out[j]].order })
	return out
}

func (e *Engine) entry(rel string) (deletion, bool) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	d, ok := e.deleting[rel]
	return d, ok
}

func (e *Engine) dropDelete(rel string, d deletion) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	if now, ok := e.deleting[rel]; ok && now.order == d.order {
		delete(e.deleting, rel)
	}
}

func (e *Engine) retryLater(rel string, d deletion) {
	e.failMu.Lock()
	defer e.failMu.Unlock()
	if now, ok := e.deleting[rel]; ok && now.order == d.order {
		now.notBefore = e.c.Now().Add(retryEvery)
		e.deleting[rel] = now
	}
}

// CommitDeletes removes from the server what has really been deleted here,
// for requests at least wait old. It never waits for a transfer: a path in
// use is left for the next round. It returns the paths given up on, with why.
func (e *Engine) CommitDeletes(ctx context.Context, wait time.Duration) map[string]error {
	refused := map[string]error{}
	now := e.c.Now()
	for _, rel := range e.queued("", func(d deletion) bool { return now.Sub(d.asked) >= wait && !now.Before(d.notBefore) }) {
		if ctx.Err() != nil {
			break
		}
		release, ok := e.claims.try(rel)
		if !ok {
			continue
		}
		if err := e.lock(ctx); err != nil {
			release()
			break
		}
		if err := e.commit(ctx, rel, false); err != nil {
			refused[rel] = err
		}
		_ = e.c.Store.Save()
		e.unlock()
		release()
	}
	return refused
}

// commit settles one queued delete. The caller holds a claim covering rel and
// the lock, so what it sees can't change before it acts. moving is set when
// the item is about to be moved: whatever is still here isn't being deleted.
// The error is only for a delete given up on.
func (e *Engine) commit(ctx context.Context, rel string, moving bool) error {
	d, ok := e.entry(rel)
	if !ok {
		return nil
	}
	l, there, err := e.c.Local.Stat(rel)
	switch {
	case err != nil:
		// Can't tell, so don't.
		if moving || e.c.Now().Sub(d.asked) >= giveUp {
			e.dropDelete(rel, d)
		}
		return nil
	case there && l.State == StateNew && l.Dir != d.dir:
		// Something of another kind has the name now: the old item did go,
		// and must leave the server before the new one can be sent.
	case there:
		// A new item of the same kind under the name (an editor's save) is
		// the new version: an ordinary edit.
		if moving || l.State == StateNew || e.c.Now().Sub(d.asked) >= giveUp {
			e.dropDelete(rel, d)
		}
		return nil
	}
	err = e.deleteNow(ctx, rel, d.dir, d.version)
	if err == nil {
		e.gen.Add(1)
		e.dropDelete(rel, d)
		return nil
	}
	real := errors.Is(err, ErrRemoteChanged) || errors.Is(err, ErrReadOnly)
	if !real && e.c.Now().Sub(d.asked) < retryFor {
		e.retryLater(rel, d) // offline, busy, or its contents not gone yet
		return nil
	}
	e.dropDelete(rel, d)
	return err
}

// settleDeletes deals with every queued delete at or under root before
// something is moved there or from there: those that have happened are sent,
// and the rest, still here, are forgotten. The caller holds the claim and
// the lock.
func (e *Engine) settleDeletes(ctx context.Context, root string) error {
	for _, rel := range e.queued(root, func(deletion) bool { return true }) {
		if err := e.commit(ctx, rel, true); err != nil {
			return err
		}
		if _, still := e.entry(rel); still {
			// The server couldn't do it now: moving would carry the
			// deleted item along, or collide with it.
			return ErrBusy
		}
	}
	return nil
}

// SettleDeletes is settleDeletes for a move out of the drive.
func (e *Engine) SettleDeletes(ctx context.Context, root string) error {
	release, err := e.claims.acquire(ctx, root)
	if err != nil {
		return err
	}
	defer release()
	if err := e.lock(ctx); err != nil {
		return err
	}
	defer e.unlock()
	return e.settleDeletes(ctx, root)
}
