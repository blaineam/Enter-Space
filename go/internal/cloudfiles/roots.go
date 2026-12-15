package cloudfiles

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

// A drive's folder holds placeholders for one remote. Pointing a different
// remote at it, or adopting a folder that already has someone's files in it,
// would upload them to the wrong place, so each folder's owner is written
// down and checked.

// owner describes one drive folder.
type owner struct {
	Root    string `json:"root"`
	Remote  string `json:"remote"`
	DriveID string `json:"driveId"`
}

const (
	ownerFile = "drive.json"
	itemsFile = "items.json"
)

func stateKey(root string) string {
	sum := sha256.Sum256([]byte(strings.ToLower(filepath.Clean(root))))
	return hex.EncodeToString(sum[:12])
}

func emptyOrMissing(dir string) (bool, error) {
	f, err := os.Open(dir)
	if errors.Is(err, fs.ErrNotExist) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	defer func() { _ = f.Close() }()
	names, err := f.Readdirnames(1)
	if len(names) > 0 {
		return false, nil
	}
	if err != nil && err.Error() != "EOF" {
		return false, err
	}
	return true, nil
}

func readOwner(dir string) (owner, error) {
	var o owner
	b, err := os.ReadFile(filepath.Join(dir, ownerFile))
	if err != nil {
		return o, err
	}
	return o, json.Unmarshal(b, &o)
}

func writeOwner(dir string, o owner) error {
	b, err := json.MarshalIndent(o, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp := filepath.Join(dir, ownerFile+".tmp")
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(dir, ownerFile))
}

// claimRoot checks that root may hold this remote and returns where the
// drive's records live.
func claimRoot(stateDir, root, remote, driveID string) (string, error) {
	dir := filepath.Join(stateDir, stateKey(root))
	empty, err := emptyOrMissing(root)
	if err != nil {
		return "", err
	}
	prev, perr := readOwner(dir)
	switch {
	case empty:
		// A fresh start: old records describe files that aren't there.
		if err := os.Remove(filepath.Join(dir, itemsFile)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return "", err
		}
	case perr != nil:
		return "", fmt.Errorf("folder %s already has files in it; choose an empty or new folder", root)
	case prev.Remote != remote:
		return "", fmt.Errorf("folder %s still has files from %s; move them elsewhere or choose another folder", root, prev.Remote)
	}
	return dir, writeOwner(dir, owner{Root: root, Remote: remote, DriveID: driveID})
}

var (
	reservedMu sync.Mutex
	reserved   = map[string]bool{}
)

// reserve takes a folder for one drive until the returned func is called.
func reserve(root string) (free func(), err error) {
	key := stateKey(root)
	reservedMu.Lock()
	defer reservedMu.Unlock()
	if reserved[key] {
		return nil, fmt.Errorf("another drive is already using the folder %s", root)
	}
	reserved[key] = true
	var once sync.Once
	return func() {
		once.Do(func() {
			reservedMu.Lock()
			defer reservedMu.Unlock()
			delete(reserved, key)
		})
	}, nil
}

// trashIDFor is the drive's own mark on the deleted files it keeps, made once
// and remembered. It follows the drive when its folder changes. A drive with
// no ID keeps it with the folder's records.
func trashIDFor(stateDir, driveID, records string) (string, error) {
	p := filepath.Join(records, "trash-id")
	if driveID != "" {
		p = filepath.Join(stateDir, "trash-id-"+stateKey(driveID))
	}
	b, err := os.ReadFile(p)
	if err == nil && engine.ValidTrashID(strings.TrimSpace(string(b))) {
		return strings.TrimSpace(string(b)), nil
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return "", err
	}
	id := engine.NewTrashID()
	return id, os.WriteFile(p, []byte(id), 0o600)
}

// owned lists the state directories belonging to a drive.
func owned(stateDir, driveID string) map[string]owner {
	out := map[string]owner{}
	entries, err := os.ReadDir(stateDir)
	if err != nil || driveID == "" {
		return out
	}
	for _, e := range entries {
		dir := filepath.Join(stateDir, e.Name())
		if o, err := readOwner(dir); err == nil && o.DriveID == driveID {
			out[dir] = o
		}
	}
	return out
}
