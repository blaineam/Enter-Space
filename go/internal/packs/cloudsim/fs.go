package cloudsim

import (
	"bytes"
	"context"
	"io"
	"io/fs"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/webdav"
)

// node is a file or folder in the simulated storage. File content is either a
// shared blob or a patterned stream of the given size, so a library of tens of
// thousands of files costs almost no memory.
type node struct {
	name  string
	dir   bool
	size  int64
	mod   time.Time
	blob  []byte // shared, never written
	fill  byte   // patterned content when blob is nil
	kids  map[string]*node
	names []string // sorted kid names, built lazily
}

func (n *node) sortedNames() []string {
	if n.names == nil || len(n.names) != len(n.kids) {
		n.names = n.names[:0]
		for k := range n.kids {
			n.names = append(n.names, k)
		}
		sort.Strings(n.names)
	}
	return n.names
}

// tree is the storage. It is read-mostly; deletes (the only write the app does)
// are recorded so a test can check what really went.
type tree struct {
	mu      sync.RWMutex
	root    *node
	deleted []string
}

func newTree() *tree {
	return &tree{root: &node{name: "", dir: true, kids: map[string]*node{}, mod: time.Date(2024, 1, 1, 0, 0, 0, 0, time.UTC)}}
}

func clean(p string) string { return strings.Trim(path.Clean("/"+p), "/") }

func (t *tree) find(p string) *node {
	p = clean(p)
	n := t.root
	if p == "" {
		return n
	}
	for _, part := range strings.Split(p, "/") {
		if !n.dir {
			return nil
		}
		n = n.kids[part]
		if n == nil {
			return nil
		}
	}
	return n
}

// put adds a file, creating folders on the way.
func (t *tree) put(p string, n *node) {
	p = clean(p)
	cur := t.root
	parts := strings.Split(p, "/")
	for _, part := range parts[:len(parts)-1] {
		next := cur.kids[part]
		if next == nil {
			next = &node{name: part, dir: true, kids: map[string]*node{}, mod: n.mod}
			cur.kids[part] = next
		}
		cur = next
	}
	n.name = parts[len(parts)-1]
	cur.kids[n.name] = n
}

type memFS struct{ t *tree }

func (m memFS) Mkdir(context.Context, string, os.FileMode) error { return os.ErrPermission }
func (m memFS) Rename(context.Context, string, string) error     { return os.ErrPermission }

func (m memFS) RemoveAll(_ context.Context, name string) error {
	m.t.mu.Lock()
	defer m.t.mu.Unlock()
	p := clean(name)
	if p == "" {
		return os.ErrPermission
	}
	parent := m.t.find(path.Dir(p))
	if parent == nil || parent.kids[path.Base(p)] == nil {
		return os.ErrNotExist
	}
	delete(parent.kids, path.Base(p))
	m.t.deleted = append(m.t.deleted, p)
	return nil
}

func (m memFS) Stat(_ context.Context, name string) (os.FileInfo, error) {
	m.t.mu.RLock()
	defer m.t.mu.RUnlock()
	n := m.t.find(name)
	if n == nil {
		return nil, os.ErrNotExist
	}
	return info{n}, nil
}

func (m memFS) OpenFile(_ context.Context, name string, flag int, _ os.FileMode) (webdav.File, error) {
	if flag&(os.O_WRONLY|os.O_RDWR|os.O_CREATE|os.O_TRUNC|os.O_APPEND) != 0 {
		return nil, os.ErrPermission // a read-only library
	}
	m.t.mu.RLock()
	defer m.t.mu.RUnlock()
	n := m.t.find(name)
	if n == nil {
		return nil, os.ErrNotExist
	}
	f := &file{n: n, t: m.t}
	if !n.dir {
		if n.blob != nil {
			f.r = bytes.NewReader(n.blob)
		} else {
			f.r = &pattern{size: n.size, b: n.fill}
		}
	}
	return f, nil
}

type info struct{ n *node }

func (i info) Name() string       { return i.n.name }
func (i info) Size() int64        { return i.n.size }
func (i info) ModTime() time.Time { return i.n.mod }
func (i info) IsDir() bool        { return i.n.dir }
func (i info) Sys() any           { return nil }
func (i info) Mode() fs.FileMode {
	if i.n.dir {
		return fs.ModeDir | 0o555
	}
	return 0o444
}

type file struct {
	n   *node
	t   *tree
	r   io.ReadSeeker
	pos int // Readdir cursor
}

func (f *file) Close() error               { return nil }
func (f *file) Write([]byte) (int, error)  { return 0, os.ErrPermission }
func (f *file) Stat() (fs.FileInfo, error) { return info{f.n}, nil }
func (f *file) Read(p []byte) (int, error) {
	if f.r == nil {
		return 0, os.ErrInvalid
	}
	return f.r.Read(p)
}
func (f *file) Seek(off int64, whence int) (int64, error) {
	if f.r == nil {
		return 0, os.ErrInvalid
	}
	return f.r.Seek(off, whence)
}

func (f *file) Readdir(count int) ([]fs.FileInfo, error) {
	f.t.mu.RLock()
	defer f.t.mu.RUnlock()
	names := f.n.sortedNames()
	if count <= 0 {
		count = len(names) - f.pos
	}
	var out []fs.FileInfo
	for ; f.pos < len(names) && len(out) < count; f.pos++ {
		out = append(out, info{f.n.kids[names[f.pos]]})
	}
	if len(out) == 0 && count > 0 {
		return nil, io.EOF
	}
	return out, nil
}

// pattern is size bytes of one repeated value, seekable, with no storage.
type pattern struct {
	size, pos int64
	b         byte
}

func (p *pattern) Read(b []byte) (int, error) {
	if p.pos >= p.size {
		return 0, io.EOF
	}
	n := int64(len(b))
	if n > p.size-p.pos {
		n = p.size - p.pos
	}
	for i := int64(0); i < n; i++ {
		b[i] = p.b
	}
	p.pos += n
	return int(n), nil
}

func (p *pattern) Seek(off int64, whence int) (int64, error) {
	switch whence {
	case io.SeekStart:
		p.pos = off
	case io.SeekCurrent:
		p.pos += off
	case io.SeekEnd:
		p.pos = p.size + off
	}
	if p.pos < 0 {
		p.pos = 0
		return 0, os.ErrInvalid
	}
	return p.pos, nil
}
