// Package engine keeps a local folder of placeholder files and a remote in
// step. It has no Windows code: the folder is reached through Local, which
// internal/cloudfiles implements with the Cloud Files API and the tests
// implement in memory, so every rule below is tested on any machine.
//
// The rules that protect people's files:
//
//   - The remote is only deleted from when the operating system reports that
//     someone deleted that item (Delete). An item that is merely missing from
//     the folder is put back.
//   - A local item with changes that haven't been uploaded is never
//     overwritten or removed. Local does those checks atomically and answers
//     ErrChanged or ErrBusy.
//   - A file changed on both sides is kept twice, never merged or replaced.
//   - A listing that failed says nothing. An item has to be missing from two
//     good listings before the local copy is removed.
package engine

import (
	"errors"
	"io"
	"time"
)

// Errors Local reports. Both mean "leave it alone and try again later".
var (
	// ErrChanged: the item has changes that haven't been uploaded, or it
	// changed since the Stamp was taken.
	ErrChanged = errors.New("the file has changed")
	// ErrBusy: another program has it open in a way that prevents this.
	ErrBusy = errors.New("the file is in use")
)

// State is how a local item relates to what was last synced.
type State int

// States.
const (
	// StateNew is an ordinary file or folder: someone created it here, or an
	// editor replaced a synced file with a new one.
	StateNew State = iota
	// StateSynced is a placeholder with nothing left to upload.
	StateSynced
	// StateModified is a placeholder changed since it was last in sync.
	StateModified
)

// Pin is the user's "Always keep on this device" / "Free up space" choice.
type Pin int

// Pin states.
const (
	PinDefault Pin = iota
	PinKeep        // download and keep
	PinOnline      // release the local copy
)

// Entry is one local file or folder.
type Entry struct {
	Name    string
	Dir     bool
	Size    int64
	ModTime time.Time
	State   State
	// OnDisk is true when a file's whole content is stored locally.
	OnDisk bool
	// HasData is true when any of the content is stored locally.
	HasData bool
	Pin     Pin
}

// Placeholder describes an item to show without its content.
type Placeholder struct {
	Name    string
	Dir     bool
	Size    int64
	ModTime time.Time
	// Print is the server version a file placeholder stands for.
	Print string
}

// Stamp identifies one version of a local file.
type Stamp struct {
	Size    int64
	ModTime int64
}

// Source is a local file opened for upload. While it is open no other
// program can write to the file.
type Source struct {
	io.ReadCloser
	Size    int64
	ModTime time.Time
	Stamp   Stamp
}

// Local is the synced folder. Paths are relative to it, use "/", and "" is
// the folder itself.
type Local interface {
	// List returns a folder's immediate contents.
	List(dir string) ([]Entry, error)
	// Stat describes one item; ok is false if there is nothing there.
	Stat(rel string) (e Entry, ok bool, err error)
	// Create adds placeholders to dir and says which it made. An item that
	// already exists is left as it is and reported as not made.
	Create(dir string, items []Placeholder) (made []bool, err error)
	// Refresh gives a synced file new size and time and drops its content,
	// only if it is still synced.
	Refresh(rel string, p Placeholder) error
	// Evict removes a synced file or an empty folder, only if it still is.
	Evict(rel string) error
	// Open opens a file for upload.
	Open(rel string) (Source, error)
	// Commit marks a file synced, only if it still matches stamp.
	Commit(rel string, stamp Stamp) error
	// CommitDir marks a folder synced.
	CommitDir(rel string) error
	// MoveAside renames a file within its folder without replacing anything.
	MoveAside(rel, newName string) error
	// Download stores a file's content locally (for "keep on this device").
	Download(rel string) error
	// Release drops a synced file's local content.
	Release(rel string) error
}
