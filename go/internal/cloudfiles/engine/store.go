package engine

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
)

// Record is what an item looked like on the remote when the two sides last
// agreed. It is the "base" that tells a local edit from a remote one.
type Record struct {
	Dir bool `json:"dir,omitempty"`
	// Print is rclone's fingerprint of a file (size, time and, where it is
	// cheap, a checksum).
	Print string `json:"print,omitempty"`
	// Listed marks a folder whose contents are kept up to date.
	Listed bool `json:"listed,omitempty"`
}

// Store holds the records, saved as one JSON file.
type Store struct {
	path  string // "" = memory only
	mu    sync.Mutex
	recs  map[string]Record
	dirty bool
}

type storeFile struct {
	Version int               `json:"version"`
	Items   map[string]Record `json:"items"`
}

// OpenStore reads path. A missing file is an empty store; a damaged one is
// set aside and treated as empty. Without records nothing is deleted or
// overwritten and differing files are kept twice. The cost: a downloaded
// file that had been removed from the server is uploaded again.
func OpenStore(path string) (*Store, error) {
	s := &Store{path: path, recs: map[string]Record{}}
	if path == "" {
		return s, nil
	}
	b, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return s, nil
	}
	if err != nil {
		return nil, err
	}
	var f storeFile
	if err := json.Unmarshal(b, &f); err != nil || f.Version != 1 {
		_ = os.Rename(path, path+".damaged")
		return s, nil
	}
	if f.Items != nil {
		s.recs = f.Items
	}
	return s, nil
}

// Get returns rel's record.
func (s *Store) Get(rel string) (Record, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	r, ok := s.recs[rel]
	return r, ok
}

// Put records rel.
func (s *Store) Put(rel string, r Record) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.recs[rel] != r {
		s.recs[rel] = r
		s.dirty = true
	}
}

func under(rel, dir string) bool {
	return dir == "" || rel == dir || strings.HasPrefix(rel, dir+"/")
}

// Drop removes only rel's own record.
func (s *Store) Drop(rel string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.recs[rel]; ok {
		delete(s.recs, rel)
		s.dirty = true
	}
}

// Forget drops rel and everything below it.
func (s *Store) Forget(rel string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for k := range s.recs {
		if under(k, rel) {
			delete(s.recs, k)
			s.dirty = true
		}
	}
}

// Move renames rel and everything below it.
func (s *Store) Move(from, to string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	moved := map[string]Record{}
	for k, v := range s.recs {
		if under(k, from) {
			moved[to+strings.TrimPrefix(k, from)] = v
			delete(s.recs, k)
			s.dirty = true
		}
	}
	for k, v := range moved {
		s.recs[k] = v
	}
}

// ListedDirs returns the folders kept up to date, parents first.
func (s *Store) ListedDirs() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []string
	for k, v := range s.recs {
		if v.Dir && v.Listed {
			out = append(out, k)
		}
	}
	sort.Strings(out)
	return out
}

// Save writes the records if they changed, replacing the file in one step.
func (s *Store) Save() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.path == "" || !s.dirty {
		return nil
	}
	b, err := json.Marshal(storeFile{Version: 1, Items: s.recs})
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return err
	}
	tmp := s.path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(b)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if err := os.Rename(tmp, s.path); err != nil {
		return err
	}
	s.dirty = false
	return nil
}
