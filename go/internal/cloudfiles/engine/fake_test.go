package engine_test

import (
	"bytes"
	"io"
	"path"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

// memLocal behaves like the Cloud Files folder: placeholders without
// content, a synced/modified state, and the same atomic refusals.
type node struct {
	dir     bool
	data    []byte
	size    int64
	mod     time.Time
	state   engine.State
	onDisk  bool
	pin     engine.Pin
	version int64
}

type memLocal struct {
	t     *testing.T
	nodes map[string]*node
	fetch func(rel string) ([]byte, error)
	clock int64
	busy  map[string]bool
	// onOpen runs after a file is opened for upload (to change it mid-way).
	onClose func(rel string)
	// beforeCreate runs between a listing and its placeholders.
	beforeCreate func()
}

func newLocal(t *testing.T) *memLocal {
	return &memLocal{t: t, nodes: map[string]*node{}, busy: map[string]bool{}}
}

func dirOf(rel string) string {
	if d := path.Dir(rel); d != "." {
		return d
	}
	return ""
}

func (m *memLocal) entry(rel string, n *node) engine.Entry {
	return engine.Entry{Name: path.Base(rel), Dir: n.dir, Size: n.size, ModTime: n.mod, State: n.state,
		OnDisk: n.dir || n.onDisk, HasData: n.onDisk, Pin: n.pin}
}

func (m *memLocal) List(dir string) ([]engine.Entry, error) {
	var out []engine.Entry
	for rel, n := range m.nodes {
		if dirOf(rel) == dir {
			out = append(out, m.entry(rel, n))
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (m *memLocal) Stat(rel string) (engine.Entry, bool, error) {
	n, ok := m.nodes[rel]
	if !ok {
		return engine.Entry{}, false, nil
	}
	return m.entry(rel, n), true, nil
}

func (m *memLocal) Create(dir string, items []engine.Placeholder) ([]bool, error) {
	if m.beforeCreate != nil {
		m.beforeCreate()
	}
	made := make([]bool, len(items))
	for i, p := range items {
		rel := path.Join(dir, p.Name)
		if _, ok := m.nodes[rel]; ok {
			continue
		}
		made[i] = true
		m.nodes[rel] = &node{dir: p.Dir, size: p.Size, mod: p.ModTime, state: engine.StateSynced}
	}
	return made, nil
}

func (m *memLocal) guard(rel string) (*node, error) {
	n, ok := m.nodes[rel]
	if !ok || n.state != engine.StateSynced {
		return nil, engine.ErrChanged
	}
	if m.busy[rel] {
		return nil, engine.ErrBusy
	}
	return n, nil
}

func (m *memLocal) Refresh(rel string, p engine.Placeholder) error {
	n, err := m.guard(rel)
	if err != nil {
		return err
	}
	n.size, n.mod, n.data, n.onDisk = p.Size, p.ModTime, nil, false
	return nil
}

func (m *memLocal) Evict(rel string) error {
	n, err := m.guard(rel)
	if err != nil {
		return err
	}
	if n.dir {
		for k := range m.nodes {
			if strings.HasPrefix(k, rel+"/") {
				return engine.ErrChanged
			}
		}
	}
	delete(m.nodes, rel)
	return nil
}

type reader struct {
	*bytes.Reader
	close func()
}

func (r reader) Close() error { r.close(); return nil }

func (m *memLocal) Open(rel string) (engine.Source, error) {
	n, ok := m.nodes[rel]
	if !ok {
		return engine.Source{}, engine.ErrChanged
	}
	if m.busy[rel] {
		return engine.Source{}, engine.ErrBusy
	}
	if !n.onDisk {
		m.t.Fatalf("opened %q for upload without its content", rel)
	}
	return engine.Source{
		ReadCloser: reader{bytes.NewReader(n.data), func() {
			if m.onClose != nil {
				m.onClose(rel)
			}
		}},
		Size: n.size, ModTime: n.mod, Stamp: engine.Stamp{Size: n.size, ModTime: n.version},
	}, nil
}

func (m *memLocal) Commit(rel string, s engine.Stamp) error {
	n, ok := m.nodes[rel]
	if !ok || n.size != s.Size || n.version != s.ModTime {
		return engine.ErrChanged
	}
	n.state = engine.StateSynced
	return nil
}

func (m *memLocal) CommitDir(rel string) error {
	m.nodes[rel].state = engine.StateSynced
	return nil
}

func (m *memLocal) MoveAside(rel, name string) error {
	to := path.Join(dirOf(rel), name)
	if _, ok := m.nodes[to]; ok {
		return engine.ErrBusy
	}
	m.nodes[to] = m.nodes[rel]
	delete(m.nodes, rel)
	return nil
}

func (m *memLocal) Download(rel string) error {
	n := m.nodes[rel]
	b, err := m.fetch(rel)
	if err != nil {
		return err
	}
	n.data, n.onDisk = b, true
	return nil
}

func (m *memLocal) Release(rel string) error {
	n, err := m.guard(rel)
	if err != nil {
		return err
	}
	n.data, n.onDisk = nil, false
	return nil
}

// ---- what a person does in Explorer ----

func (m *memLocal) write(rel, content string) {
	m.clock++
	mod := time.Date(2030, 1, 1, 0, 0, 0, 0, time.UTC).Add(time.Duration(m.clock) * time.Minute)
	n, ok := m.nodes[rel]
	if !ok {
		n = &node{state: engine.StateNew}
		m.nodes[rel] = n
	} else if n.state == engine.StateSynced {
		n.state = engine.StateModified
	}
	n.data, n.size, n.mod, n.onDisk, n.version = []byte(content), int64(len(content)), mod, true, m.clock
}

func (m *memLocal) mkdir(rel string) { m.nodes[rel] = &node{dir: true, state: engine.StateNew} }

func (m *memLocal) names() []string {
	var out []string
	for k := range m.nodes {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func (m *memLocal) read(rel string) string {
	m.t.Helper()
	n, ok := m.nodes[rel]
	if !ok {
		m.t.Fatalf("no local %q (have %v)", rel, m.names())
	}
	if !n.onDisk {
		if err := m.Download(rel); err != nil {
			m.t.Fatalf("download %q: %v", rel, err)
		}
	}
	return string(n.data)
}

var _ io.ReadCloser = reader{}
