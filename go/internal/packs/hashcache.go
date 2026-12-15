package packs

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// HashCache remembers the fingerprints Doppel had to download a file to learn,
// so scanning the same storage again is instant for every file that has not
// changed. An entry is only trusted while the file's size and modification
// time are the same as when it was hashed; anything else is read again.
type HashCache struct {
	mu    sync.Mutex
	path  string
	m     map[string]cacheEntry
	dirty bool
}

type cacheEntry struct {
	MD5   string `json:"md5,omitempty"`
	Phash string `json:"ph,omitempty"` // 16 hex digits
}

// cacheMax bounds the file; past it the oldest half is simply dropped by
// starting over (it is only a cache).
const cacheMax = 400_000

// LoadHashCache reads the cache at path (empty path: memory only).
func LoadHashCache(path string) *HashCache {
	c := &HashCache{path: path, m: map[string]cacheEntry{}}
	if path != "" {
		if b, err := os.ReadFile(path); err == nil {
			_ = json.Unmarshal(b, &c.m) // a damaged cache is just empty
		}
	}
	if c.m == nil {
		c.m = map[string]cacheEntry{}
	}
	return c
}

func cacheKey(fs, p string, size int64, mod time.Time) string {
	return fmt.Sprintf("%s|%s|%d|%d", fs, p, size, mod.UnixNano())
}

// MD5 returns a remembered content hash.
func (c *HashCache) MD5(fs, p string, size int64, mod time.Time) (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	e, ok := c.m[cacheKey(fs, p, size, mod)]
	return e.MD5, ok && e.MD5 != ""
}

// Phash returns a remembered perceptual hash.
func (c *HashCache) Phash(fs, p string, size int64, mod time.Time) (uint64, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	e, ok := c.m[cacheKey(fs, p, size, mod)]
	if !ok || e.Phash == "" {
		return 0, false
	}
	var v uint64
	_, err := fmt.Sscanf(e.Phash, "%x", &v)
	return v, err == nil
}

// PutMD5 stores a content hash.
func (c *HashCache) PutMD5(fs, p string, size int64, mod time.Time, md5 string) {
	c.mu.Lock()
	k := cacheKey(fs, p, size, mod)
	e := c.m[k]
	e.MD5 = md5
	c.m[k], c.dirty = e, true
	c.mu.Unlock()
}

// PutPhash stores a perceptual hash.
func (c *HashCache) PutPhash(fs, p string, size int64, mod time.Time, h uint64) {
	c.mu.Lock()
	k := cacheKey(fs, p, size, mod)
	e := c.m[k]
	e.Phash = fmt.Sprintf("%016x", h)
	c.m[k], c.dirty = e, true
	c.mu.Unlock()
}

// Save writes the cache if it changed.
func (c *HashCache) Save() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.path == "" || !c.dirty {
		return nil
	}
	if len(c.m) > cacheMax {
		c.m = map[string]cacheEntry{}
	}
	b, err := json.Marshal(c.m)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(c.path), 0o700); err != nil {
		return err
	}
	tmp := c.path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	c.dirty = false
	return os.Rename(tmp, c.path)
}
