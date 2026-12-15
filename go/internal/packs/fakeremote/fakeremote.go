// Package fakeremote is an in-memory storage that answers the rc calls the
// paid libraries make, so their tests need no network and no rclone config.
package fakeremote

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/blaineam/enter-space/go/internal/rcl"
)

// File is one stored file.
type File struct {
	Data    []byte
	ModTime time.Time
	MD5     string // reported by list when set (like a backend with native hashes)
}

// Remote is the fake storage. Paths are slash paths without a leading slash.
type Remote struct {
	mu      sync.Mutex
	Files   map[string]File
	Calls   []string
	FailDir string // listing this folder fails
}

// New returns an empty remote.
func New() *Remote { return &Remote{Files: map[string]File{}} }

// Put stores a file.
func (r *Remote) Put(p string, data []byte, mod time.Time, md5 string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.Files[p] = File{Data: data, ModTime: mod, MD5: md5}
}

// Has reports whether a file exists.
func (r *Remote) Has(p string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	_, ok := r.Files[p]
	return ok
}

// Called returns how many calls to method were made.
func (r *Remote) Called(method string) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := 0
	for _, c := range r.Calls {
		if c == method {
			n++
		}
	}
	return n
}

// Call implements rcl.Caller.
func (r *Remote) Call(ctx context.Context, method string, in rcl.Params) (rcl.Params, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.Calls = append(r.Calls, method)
	str := func(k string) string { s, _ := in[k].(string); return strings.Trim(s, "/") }
	switch method {
	case "operations/list":
		dir := str("remote")
		if r.FailDir != "" && dir == r.FailDir {
			return nil, errors.New("permission denied")
		}
		opt, _ := in["opt"].(rcl.Params)
		showHash, _ := opt["showHash"].(bool)
		seen := map[string]bool{}
		var list []map[string]any
		names := make([]string, 0, len(r.Files))
		for p := range r.Files {
			names = append(names, p)
		}
		sort.Strings(names)
		for _, p := range names {
			rel := p
			if dir != "" {
				if !strings.HasPrefix(p, dir+"/") {
					continue
				}
				rel = strings.TrimPrefix(p, dir+"/")
			}
			if i := strings.Index(rel, "/"); i >= 0 {
				d := rel[:i]
				if !seen[d] {
					seen[d] = true
					list = append(list, map[string]any{"Name": d, "Path": path.Join(dir, d), "IsDir": true, "Size": -1})
				}
				continue
			}
			f := r.Files[p]
			it := map[string]any{"Name": rel, "Path": p, "Size": len(f.Data), "ModTime": f.ModTime.Format(time.RFC3339), "IsDir": false}
			if showHash && f.MD5 != "" {
				it["Hashes"] = map[string]string{"md5": f.MD5}
			}
			list = append(list, it)
		}
		return rcl.Params{"list": list}, nil
	case "operations/hashsumfile":
		f, ok := r.Files[str("remote")]
		if !ok {
			return nil, errors.New("object not found")
		}
		return rcl.Params{"hash": fmt.Sprintf("dl%x", f.Data), "hashType": "md5"}, nil
	case "operations/copyfile":
		f, ok := r.Files[str("srcRemote")]
		if !ok {
			return nil, errors.New("object not found")
		}
		dst, _ := in["dstFs"].(string)
		root := filepath.Clean(dst)
		target := filepath.Join(root, filepath.Clean(str("dstRemote")))
		if rel, err := filepath.Rel(root, target); err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			return nil, errors.New("destination escapes root")
		}
		return rcl.Params{}, os.WriteFile(target, f.Data, 0o600)
	case "operations/deletefile":
		p := str("remote")
		if _, ok := r.Files[p]; !ok {
			return nil, errors.New("object not found")
		}
		delete(r.Files, p)
		return rcl.Params{}, nil
	case "operations/purge":
		p := str("remote")
		for k := range r.Files {
			if strings.HasPrefix(k, p+"/") {
				delete(r.Files, k)
			}
		}
		return rcl.Params{}, nil
	}
	return nil, fmt.Errorf("fake remote: no method %s", method)
}

// Open implements packs.Opener.
func (r *Remote) Open(ctx context.Context, _ string, p string, offset, count int64) (io.ReadCloser, int64, error) {
	if err := ctx.Err(); err != nil {
		return nil, 0, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.Calls = append(r.Calls, "open")
	f, ok := r.Files[strings.Trim(p, "/")]
	if !ok {
		return nil, 0, errors.New("object not found")
	}
	d := f.Data
	if offset > int64(len(d)) {
		offset = int64(len(d))
	}
	d = d[offset:]
	if count >= 0 && count < int64(len(d)) {
		d = d[:count]
	}
	return io.NopCloser(bytes.NewReader(d)), int64(len(f.Data)), nil
}
