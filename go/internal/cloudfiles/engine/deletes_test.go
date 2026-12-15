package engine_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

// ask is Windows' delete request; gone is the item really leaving the folder.
func (r *rig) ask(rel string, dir bool) {
	r.t.Helper()
	if err := r.e.Deleting(ctx, rel, dir); err != nil {
		r.t.Fatal(err)
	}
}

func (r *rig) commit() {
	r.t.Helper()
	if refused := r.e.CommitDeletes(ctx, 0); len(refused) > 0 {
		r.t.Fatalf("refused: %v", refused)
	}
}

// What Windows sends to recycle a file: delete, undelete, then a move.
func TestRecyclingDoesNotDeleteFromTheServer(t *testing.T) {
	r := newRig(t)
	r.put("online.txt", "never downloaded")
	r.open("")
	r.ask("online.txt", false)
	r.wantServer(map[string]string{"online.txt": "never downloaded"}) // asking changes nothing
	r.e.Undelete("online.txt")
	r.commit()
	r.wantServer(map[string]string{"online.txt": "never downloaded"})
}

// For a folder the shell asks about every file, takes the files back but not
// the folders, then moves the top folder.
func TestRecyclingAFolderDoesNotDeleteFromTheServer(t *testing.T) {
	r := newRig(t)
	r.put("album/a.txt", "a")
	r.put("album/deeper/b.txt", "b")
	r.open("")
	r.open("album")
	r.open("album/deeper")
	for _, f := range []string{"album/a.txt", "album/deeper/b.txt"} {
		r.ask(f, false)
		r.e.Undelete(f)
	}
	r.ask("album/deeper", true)
	r.ask("album", true)
	r.commit()            // everything is still here
	r.e.Undelete("album") // the move of the folder arrives
	r.commit()
	r.wantServer(map[string]string{"album/a.txt": "a", "album/deeper/b.txt": "b"})
}

func TestADeleteIsSentOnceTheFileIsReallyGone(t *testing.T) {
	r := newRig(t)
	r.put("d/a.txt", "a")
	r.put("d/b.txt", "b")
	r.open("")
	r.open("d")
	r.ask("d/a.txt", false)
	r.ask("d/b.txt", false)
	r.ask("d", true)
	r.commit()
	if len(r.server()) != 2 {
		t.Fatal("deleted while still here")
	}
	for _, p := range []string{"d/a.txt", "d/b.txt", "d"} {
		delete(r.local.nodes, p)
	}
	r.pull() // must not put them back before the delete is sent
	r.wantLocal()
	r.commit()
	r.wantServer(map[string]string{})
	if _, err := os.Stat(filepath.Join(r.root, "d")); err == nil {
		t.Fatal("the folder stayed")
	}
}

// Some programs delete the original and put the new version in its place.
func TestDeleteThenRecreateIsAnEdit(t *testing.T) {
	r := newRig(t)
	r.put("doc.txt", "v1")
	r.open("")
	r.ask("doc.txt", false)
	delete(r.local.nodes, "doc.txt")
	r.local.write("doc.txt", "v2")
	r.commit()
	r.push()
	r.wantServer(map[string]string{"doc.txt": "v2"})
}

func TestDeleteIsRefusedUpFrontWhenItWouldLoseSomething(t *testing.T) {
	r := newRig(t)
	r.put("a.txt", "alpha")
	r.open("")
	r.put("a.txt", "changed by someone else")
	if err := r.e.Deleting(ctx, "a.txt", false); !errors.Is(err, engine.ErrRemoteChanged) {
		t.Fatalf("got %v", err)
	}
	// Changed between the request and the delete: kept as well.
	r.pull()
	r.ask("a.txt", false)
	delete(r.local.nodes, "a.txt")
	r.put("a.txt", "changed again, just now")
	if refused := r.e.CommitDeletes(ctx, 0); !errors.Is(refused["a.txt"], engine.ErrRemoteChanged) {
		t.Fatalf("got %v", refused)
	}
	r.wantServer(map[string]string{"a.txt": "changed again, just now"})
}

// local does what Windows does once a rename has been allowed.
func (r *rig) moved(from, to string) {
	for k, n := range r.local.nodes {
		if k == from || strings.HasPrefix(k, from+"/") {
			delete(r.local.nodes, k)
			r.local.nodes[to+strings.TrimPrefix(k, from)] = n
		}
	}
	r.e.Settled(from, to)
}

// Delete a, then move never-downloaded b onto its name while the server is
// slow: the queued delete of the old a must never remove b.
func TestAQueuedDeleteNeverRemovesWhatMovedIntoItsPlace(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	r := newRig(t, func(c *engine.Config) {
		real := c.Fs.Features().Move
		c.Fs.Features().Move = func(ctx context.Context, src fs.Object, to string) (fs.Object, error) {
			if src.Remote() == "b.txt" {
				close(started)
				<-release
			}
			return real(ctx, src, to)
		}
	})
	r.put("a.txt", "old a")
	r.put("b.txt", "precious b, never downloaded")
	r.open("")
	r.ask("a.txt", false)
	delete(r.local.nodes, "a.txt")
	done := make(chan error, 1)
	go func() { done <- r.e.Rename(ctx, "b.txt", "a.txt", false) }()
	<-started
	r.commit() // due while the move is running
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	r.moved("b.txt", "a.txt")
	r.commit()
	r.commit()
	r.wantServer(map[string]string{"a.txt": "precious b, never downloaded"})
}

func TestRenamingAFolderKeepsEarlierDeletes(t *testing.T) {
	r := newRig(t)
	r.put("d/secret.txt", "delete me")
	r.put("d/keep.txt", "keep")
	r.open("")
	r.open("d")
	r.ask("d/secret.txt", false)
	delete(r.local.nodes, "d/secret.txt")
	if err := r.e.Rename(ctx, "d", "e", true); err != nil {
		t.Fatal(err)
	}
	r.moved("d", "e")
	r.commit()
	r.wantServer(map[string]string{"e/keep.txt": "keep"})
}

func TestAReusedNameWorksAtOnce(t *testing.T) {
	t.Run("a file becomes a folder", func(t *testing.T) {
		r := newRig(t)
		r.put("x", "a file")
		r.open("")
		r.ask("x", false)
		delete(r.local.nodes, "x")
		r.local.mkdir("x")
		r.local.write("x/new.txt", "inside")
		r.commit()
		r.push()
		r.wantServer(map[string]string{"x/new.txt": "inside"})
	})
	t.Run("another folder takes a deleted folder's name", func(t *testing.T) {
		r := newRig(t)
		r.put("old/a.txt", "a")
		r.put("new/b.txt", "b")
		r.open("")
		r.open("old")
		r.open("new")
		r.ask("old/a.txt", false)
		r.ask("old", true)
		delete(r.local.nodes, "old/a.txt")
		delete(r.local.nodes, "old")
		if err := r.e.Rename(ctx, "new", "old", true); err != nil {
			t.Fatal(err)
		}
		r.wantServer(map[string]string{"old/b.txt": "b"})
	})
}

func TestADeleteDoesNotWaitForAnUpload(t *testing.T) {
	var s slow
	r := newRig(t, func(c *engine.Config) {
		s = slow{c.Local.(*memLocal), make(chan struct{}), make(chan struct{})}
		c.Local = s
	})
	r.put("other.txt", "o")
	r.open("")
	r.local.write("big.bin", "huge")
	r.ask("other.txt", false)
	done := make(chan error, 1)
	go func() { _, err := r.e.PushAll(ctx); done <- err }()
	<-s.started
	r.ask("big.bin", false) // delete of the file being sent
	delete(r.local.nodes, "other.txt")
	finished := make(chan struct{})
	go func() { r.e.CommitDeletes(ctx, 0); close(finished) }()
	select {
	case <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("waited for the upload")
	}
	if _, still := r.server()["other.txt"]; still {
		t.Fatal("the unrelated delete wasn't sent")
	}
	close(s.release)
	<-done
}

// A server that can't do it now is asked again.
func TestAFailedDeleteIsRetried(t *testing.T) {
	now := time.Date(2031, 1, 1, 0, 0, 0, 0, time.UTC)
	r := newRig(t, func(c *engine.Config) { c.Now = func() time.Time { return now } })
	r.put("a.txt", "a")
	r.open("")
	r.ask("a.txt", false)
	delete(r.local.nodes, "a.txt")
	away := r.root + ".away"
	if err := os.Rename(r.root, away); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(r.root, nil, 0o644); err != nil { // listing fails
		t.Fatal(err)
	}
	r.commit()
	if r.e.DeletesPending() != 1 {
		t.Fatal("gave up")
	}
	_ = os.Remove(r.root)
	if err := os.Rename(away, r.root); err != nil {
		t.Fatal(err)
	}
	now = now.Add(time.Minute)
	r.commit()
	r.wantServer(map[string]string{})
}
