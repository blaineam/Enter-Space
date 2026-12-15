package packs

import (
	"context"
	"path"
	"sort"
	"strings"
	"sync"

	"github.com/blaineam/enter-space/go/internal/rcl"
)

// Node is a folder in the Space Inspector tree. Files are counted into their
// folder rather than kept, so a scan of millions of files stays small.
type Node struct {
	Name     string
	Path     string
	Bytes    int64 // this folder and everything under it
	Files    int64
	Own      int64 // bytes of files directly in this folder
	Children map[string]*Node
	Top      []FileRow // the biggest files directly here (capped)
	done     bool
}

// FileRow is one file kept for display.
type FileRow struct {
	Name  string
	Path  string
	Bytes int64
}

// topFiles is how many of a folder's biggest files are kept by name.
const topFiles = 50

// InspectorState is what the UI polls while a scan runs.
type InspectorState struct {
	FS      string `json:"fs"`
	Path    string `json:"path"`
	Running bool   `json:"running"`
	Done    bool   `json:"done"`
	Files   int64  `json:"files"`
	Folders int64  `json:"folders"`
	Bytes   int64  `json:"bytes"`
	Current string `json:"current"`
	Skipped int    `json:"skipped"` // folders that could not be read
	Error   string `json:"error,omitempty"`
}

// Inspector scans one storage folder and answers "what is using space".
type Inspector struct {
	job  Job
	mu   sync.Mutex
	st   InspectorState
	root *Node
}

// Start begins a scan of fsName:dir, replacing any earlier one.
func (in *Inspector) Start(c rcl.Caller, fsName, dir string) {
	dir = strings.Trim(dir, "/")
	// Set up before returning, so a poll right after Start already sees the
	// scan (and an empty tree) instead of "scan a folder first".
	in.job.Stop()
	root := &Node{Name: path.Base(dir), Path: dir, Children: map[string]*Node{}}
	if dir == "" {
		root.Name = fsName
	}
	in.mu.Lock()
	in.st = InspectorState{FS: fsName, Path: dir, Running: true}
	in.root = root
	in.mu.Unlock()
	in.job.Start(func(ctx context.Context) {
		err := Walk(ctx, c, fsName, dir, false, func(d string, entries []Entry) error {
			in.mu.Lock()
			defer in.mu.Unlock()
			n := in.ensure(root, d)
			n.Own, n.Files, n.Top = 0, 0, nil
			for _, e := range entries {
				if e.IsDir {
					in.st.Folders++
					if n.Children[e.Name] == nil {
						n.Children[e.Name] = &Node{Name: e.Name, Path: e.Path, Children: map[string]*Node{}}
					}
					continue
				}
				if e.Size > 0 {
					n.Own += e.Size
				}
				n.Files++
				in.st.Files++
				if e.Size > 0 {
					in.st.Bytes += e.Size
				}
				n.Top = append(n.Top, FileRow{Name: e.Name, Path: e.Path, Bytes: max(e.Size, 0)})
			}
			sort.Slice(n.Top, func(i, j int) bool { return n.Top[i].Bytes > n.Top[j].Bytes })
			if len(n.Top) > topFiles {
				n.Top = n.Top[:topFiles]
			}
			n.done = true
			in.st.Current = d
			in.total(root)
			return nil
		}, func(string, error) {
			in.mu.Lock()
			in.st.Skipped++
			in.mu.Unlock()
		})
		in.mu.Lock()
		in.st.Running = false
		in.st.Current = ""
		switch {
		case err != nil && ctx.Err() != nil:
			in.st.Error = "stopped"
		case err != nil:
			in.st.Error = err.Error()
		default:
			in.st.Done = true
		}
		in.mu.Unlock()
	})
}

// ensure finds the node for folder d, creating the chain if listing order
// skipped a parent (it cannot, but a nil would panic a daemon).
func (in *Inspector) ensure(root *Node, d string) *Node {
	if d == root.Path {
		return root
	}
	rel := strings.TrimPrefix(strings.TrimPrefix(d, root.Path), "/")
	n := root
	for _, part := range strings.Split(rel, "/") {
		c := n.Children[part]
		if c == nil {
			c = &Node{Name: part, Path: path.Join(n.Path, part), Children: map[string]*Node{}}
			n.Children[part] = c
		}
		n = c
	}
	return n
}

// total recomputes Bytes bottom-up. Cheap enough at one call per folder because
// it only runs over folders seen so far.
func (in *Inspector) total(n *Node) int64 {
	sum := n.Own
	for _, c := range n.Children {
		sum += in.total(c)
	}
	n.Bytes = sum
	return sum
}

// Stop cancels a running scan.
func (in *Inspector) Stop() { in.job.Stop() }

// Wait blocks until the scan ends (tests).
func (in *Inspector) Wait() { in.job.Wait() }

// State returns the scan progress.
func (in *Inspector) State() InspectorState {
	in.mu.Lock()
	defer in.mu.Unlock()
	return in.st
}

// Row is one line of a folder's breakdown.
type Row struct {
	Name    string  `json:"name"`
	Path    string  `json:"path"`
	IsDir   bool    `json:"isDir"`
	Bytes   int64   `json:"bytes"`
	Files   int64   `json:"files"`
	Percent float64 `json:"percent"` // of the folder being shown
	Ready   bool    `json:"ready"`   // false while the scan has not reached it
}

// Level is one folder shown with its largest children.
type Level struct {
	Path  string `json:"path"`
	Bytes int64  `json:"bytes"`
	Files int64  `json:"files"`
	Rows  []Row  `json:"rows"`
	More  int    `json:"more"` // rows cut by the limit
}

// Level returns folder p (empty = scan root) biggest first. Files directly in
// the folder come back as one "files here" row. ok is false for an unknown path.
func (in *Inspector) Level(p string, limit int) (Level, bool) {
	in.mu.Lock()
	defer in.mu.Unlock()
	if in.root == nil {
		return Level{}, false
	}
	p = strings.Trim(p, "/")
	if p == "" {
		p = in.root.Path
	}
	if !Within(in.root.Path, p) {
		return Level{}, false
	}
	n := in.root
	if p != in.root.Path {
		for _, part := range strings.Split(strings.TrimPrefix(strings.TrimPrefix(p, in.root.Path), "/"), "/") {
			if n = n.Children[part]; n == nil {
				return Level{}, false
			}
		}
	}
	lv := Level{Path: n.Path, Bytes: n.Bytes, Rows: []Row{}}
	for _, c := range n.Children {
		lv.Rows = append(lv.Rows, Row{Name: c.Name, Path: c.Path, IsDir: true, Bytes: c.Bytes, Files: in.filesUnder(c), Ready: c.done})
	}
	lv.Files = in.filesUnder(n)
	var shown, shownBytes int64
	for _, f := range n.Top {
		lv.Rows = append(lv.Rows, Row{Name: f.Name, Path: f.Path, Bytes: f.Bytes, Files: 1, Ready: true})
		shown++
		shownBytes += f.Bytes
	}
	if n.Files > shown { // the smaller files past the cap, as one line
		lv.Rows = append(lv.Rows, Row{Name: "", Path: n.Path, Bytes: n.Own - shownBytes, Files: n.Files - shown, Ready: n.done})
	}
	sort.Slice(lv.Rows, func(i, j int) bool {
		if lv.Rows[i].Bytes != lv.Rows[j].Bytes {
			return lv.Rows[i].Bytes > lv.Rows[j].Bytes
		}
		return lv.Rows[i].Name < lv.Rows[j].Name
	})
	for i := range lv.Rows {
		if n.Bytes > 0 {
			lv.Rows[i].Percent = float64(lv.Rows[i].Bytes) * 100 / float64(n.Bytes)
		}
	}
	if limit > 0 && len(lv.Rows) > limit {
		lv.More = len(lv.Rows) - limit
		lv.Rows = lv.Rows[:limit]
	}
	return lv, true
}

func (in *Inspector) filesUnder(n *Node) int64 {
	f := n.Files
	for _, c := range n.Children {
		f += in.filesUnder(c)
	}
	return f
}

// Forget drops a deleted folder or file from the tree so the numbers update without a
// rescan. It reports how many bytes went away.
func (in *Inspector) Forget(p string) int64 {
	in.mu.Lock()
	defer in.mu.Unlock()
	if in.root == nil {
		return 0
	}
	p = strings.Trim(p, "/")
	parent, name := path.Dir(p), path.Base(p)
	if parent == "." {
		parent = ""
	}
	n := in.root
	if parent != in.root.Path {
		if !Within(in.root.Path, parent) {
			return 0
		}
		for _, part := range strings.Split(strings.TrimPrefix(strings.TrimPrefix(parent, in.root.Path), "/"), "/") {
			if n = n.Children[part]; n == nil {
				return 0
			}
		}
	}
	c := n.Children[name]
	if c == nil {
		for i, f := range n.Top {
			if f.Name == name {
				n.Top = append(n.Top[:i], n.Top[i+1:]...)
				n.Own -= f.Bytes
				n.Files--
				in.total(in.root)
				return f.Bytes
			}
		}
		return 0
	}
	delete(n.Children, name)
	in.total(in.root)
	return c.Bytes
}

// Root returns the scanned fs and folder.
func (in *Inspector) Root() (fsName, dir string, ok bool) {
	in.mu.Lock()
	defer in.mu.Unlock()
	return in.st.FS, in.st.Path, in.root != nil
}
