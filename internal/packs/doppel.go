package packs

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/blaineam/enter-space-light/internal/rcl"
)

// DoppelFile is one file in a duplicate group.
type DoppelFile struct {
	Path    string    `json:"path"`
	Name    string    `json:"name"`
	Size    int64     `json:"size"`
	ModTime time.Time `json:"modTime"`
	Keep    bool      `json:"keep"`
}

// DoppelGroup is files that are the same (exact) or look the same (visual).
type DoppelGroup struct {
	ID     int          `json:"id"`
	Kind   string       `json:"kind"` // "exact" | "visual"
	Files  []DoppelFile `json:"files"`
	Wasted int64        `json:"wasted"` // what deleting every copy but the kept one frees
}

// DoppelOptions pick what a scan looks for.
type DoppelOptions struct {
	Visual    bool // also find look-alike pictures (downloads each picture once)
	Threshold int  // largest hash distance that still counts as a look-alike (default 10)
	MaxImage  int64
	MaxImages int
}

// DoppelState is the progress the UI polls.
type DoppelState struct {
	FS      string `json:"fs"`
	Path    string `json:"path"`
	Phase   string `json:"phase"` // listing | hashing | looking | done
	Running bool   `json:"running"`
	Done    bool   `json:"done"`
	Files   int    `json:"files"`
	Hashed  int    `json:"hashed"`
	Groups  int    `json:"groups"`
	Wasted  int64  `json:"wasted"`
	Current string `json:"current"`
	Skipped int    `json:"skipped"`
	Cached  int    `json:"cached"` // fingerprints reused from an earlier scan
	Error   string `json:"error,omitempty"`
}

// Doppel finds duplicates under one storage folder.
type Doppel struct {
	job Job
	mu  sync.Mutex
	st  DoppelState
	grp []DoppelGroup
	fs  string
	// TempDir is where look-alike scans park a picture while hashing it.
	TempDir string
	// CachePath, when set, persists fingerprints between scans (hashcache.go).
	CachePath string

	cache *HashCache
}

// transferWorkers is how many files are downloaded at once for hashing.
const transferWorkers = 6

const (
	defaultThreshold = 10
	defaultMaxImage  = 40 << 20
	defaultMaxImages = 20000
)

// Start begins a scan, replacing any earlier one and its result.
func (d *Doppel) Start(c rcl.Caller, fsName, dir string, opt DoppelOptions) {
	dir = strings.Trim(dir, "/")
	if opt.Threshold <= 0 || opt.Threshold > 16 {
		opt.Threshold = defaultThreshold
	}
	if opt.MaxImage <= 0 {
		opt.MaxImage = defaultMaxImage
	}
	if opt.MaxImages <= 0 {
		opt.MaxImages = defaultMaxImages
	}
	d.job.Stop()
	d.mu.Lock()
	d.st = DoppelState{FS: fsName, Path: dir, Phase: "listing", Running: true}
	d.grp, d.fs = nil, fsName
	d.mu.Unlock()
	d.cache = LoadHashCache(d.CachePath)
	cache := d.cache
	d.job.Start(func(ctx context.Context) {
		defer func() { _ = cache.Save() }()
		groups, err := d.scan(ctx, c, fsName, dir, opt)
		d.mu.Lock()
		defer d.mu.Unlock()
		d.st.Running = false
		d.st.Current = ""
		if err != nil {
			d.st.Error = "stopped"
			if ctx.Err() == nil {
				d.st.Error = err.Error()
			}
			return
		}
		d.grp = groups
		d.st.Done, d.st.Phase = true, "done"
		d.st.Groups = len(groups)
		for _, g := range groups {
			d.st.Wasted += g.Wasted
		}
	})
}

func (d *Doppel) set(f func(*DoppelState)) { d.mu.Lock(); f(&d.st); d.mu.Unlock() }

type fileRec struct {
	DoppelFile
	hash string
}

// preferredHash picks one hash per file so two files compare like with like.
func preferredHash(h map[string]string) string {
	for _, t := range []string{"md5", "sha1", "sha256", "whirlpool"} {
		if v := h[t]; v != "" {
			return t + ":" + strings.ToLower(v)
		}
	}
	keys := make([]string, 0, len(h))
	for k, v := range h {
		if v != "" {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	if len(keys) > 0 {
		return keys[0] + ":" + strings.ToLower(h[keys[0]])
	}
	return ""
}

func (d *Doppel) scan(ctx context.Context, c rcl.Caller, fsName, dir string, opt DoppelOptions) ([]DoppelGroup, error) {
	var files []*fileRec
	err := Walk(ctx, c, fsName, dir, true, func(cur string, entries []Entry) error {
		for _, e := range entries {
			if e.IsDir || e.Size <= 0 { // empty files are all "the same"; not worth listing
				continue
			}
			files = append(files, &fileRec{DoppelFile: DoppelFile{Path: e.Path, Name: e.Name, Size: e.Size, ModTime: e.ModTime}, hash: preferredHash(e.Hashes)})
		}
		d.set(func(s *DoppelState) { s.Files = len(files); s.Current = cur })
		return nil
	}, func(string, error) { d.set(func(s *DoppelState) { s.Skipped++ }) })
	if err != nil {
		return nil, err
	}

	// A file with no native hash only needs one when another file has its size.
	d.set(func(s *DoppelState) { s.Phase = "hashing" })
	bySize := map[int64][]*fileRec{}
	for _, f := range files {
		bySize[f.Size] = append(bySize[f.Size], f)
	}
	var need []*fileRec
	for _, same := range bySize {
		if len(same) < 2 {
			continue
		}
		for _, f := range same {
			if f.hash != "" {
				continue
			}
			if h, ok := d.cache.MD5(fsName, f.Path, f.Size, f.ModTime); ok {
				f.hash = "md5:" + h
				d.set(func(s *DoppelState) { s.Cached++ })
				continue
			}
			need = append(need, f)
		}
	}
	sort.Slice(need, func(i, j int) bool { return need[i].Path < need[j].Path })
	if err := Each(ctx, transferWorkers, need, func(_ int, f *fileRec) {
		out, err := c.Call(ctx, "operations/hashsumfile", rcl.Params{"fs": fsName, "remote": f.Path, "hashType": "md5", "download": true})
		if err != nil {
			if ctx.Err() == nil {
				d.set(func(s *DoppelState) { s.Skipped++ })
			}
			return
		}
		if h, _ := out["hash"].(string); h != "" {
			f.hash = "md5:" + strings.ToLower(h)
			d.cache.PutMD5(fsName, f.Path, f.Size, f.ModTime, strings.ToLower(h))
		}
		d.set(func(s *DoppelState) { s.Hashed++; s.Current = f.Path })
	}); err != nil {
		return nil, err
	}

	exact := map[string][]*fileRec{}
	for _, f := range files {
		if f.hash != "" {
			k := fmt.Sprintf("%d/%s", f.Size, f.hash)
			exact[k] = append(exact[k], f)
		}
	}
	var groups []DoppelGroup
	var reps []*fileRec // one stand-in per distinct content, for the look-alike pass
	inExact := map[*fileRec][]*fileRec{}
	keys := make([]string, 0, len(exact))
	for k := range exact {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		g := exact[k]
		if len(g) > 1 {
			groups = append(groups, makeGroup("exact", g))
		}
		inExact[g[0]] = g
	}
	for _, f := range files {
		if f.hash == "" {
			inExact[f] = []*fileRec{f}
		}
	}
	for r := range inExact {
		reps = append(reps, r)
	}
	sort.Slice(reps, func(i, j int) bool { return reps[i].Path < reps[j].Path })

	if opt.Visual {
		vg, err := d.lookAlikes(ctx, c, fsName, reps, inExact, opt)
		if err != nil {
			return nil, err
		}
		groups = append(groups, vg...)
	}
	sort.SliceStable(groups, func(i, j int) bool { return groups[i].Wasted > groups[j].Wasted })
	for i := range groups {
		groups[i].ID = i + 1
	}
	return groups, nil
}

func makeGroup(kind string, recs []*fileRec) DoppelGroup {
	g := DoppelGroup{Kind: kind}
	for _, r := range recs {
		g.Files = append(g.Files, r.DoppelFile)
	}
	sort.Slice(g.Files, func(i, j int) bool { return g.Files[i].Path < g.Files[j].Path })
	SuggestKeep(g.Files, KeepOldest)
	for _, f := range g.Files {
		if !f.Keep {
			g.Wasted += f.Size
		}
	}
	return g
}

// Keep rules: which copy to leave when cleaning a group.
const (
	KeepOldest   = "oldest"   // the earliest modified (usually the original)
	KeepNewest   = "newest"   // the latest modified
	KeepLargest  = "largest"  // the biggest file (best quality for look-alikes)
	KeepShortest = "shortest" // the shortest name ("photo.jpg" over "photo (1).jpg")
)

// SuggestKeep marks exactly one file Keep, by rule, ties broken by shorter then
// alphabetical path so the choice is stable between scans.
func SuggestKeep(files []DoppelFile, rule string) {
	if len(files) == 0 {
		return
	}
	better := func(a, b DoppelFile) bool {
		switch rule {
		case KeepNewest:
			if !a.ModTime.Equal(b.ModTime) {
				return a.ModTime.After(b.ModTime)
			}
		case KeepLargest:
			if a.Size != b.Size {
				return a.Size > b.Size
			}
		case KeepShortest:
			if len(a.Name) != len(b.Name) {
				return len(a.Name) < len(b.Name)
			}
		default:
			if !a.ModTime.Equal(b.ModTime) {
				return a.ModTime.Before(b.ModTime)
			}
		}
		if len(a.Path) != len(b.Path) {
			return len(a.Path) < len(b.Path)
		}
		return a.Path < b.Path
	}
	best := 0
	for i := range files {
		files[i].Keep = false
		if better(files[i], files[best]) {
			best = i
		}
	}
	files[best].Keep = true
}

// ValidRule reports whether rule is a known keep rule.
func ValidRule(rule string) bool {
	switch rule {
	case KeepOldest, KeepNewest, KeepLargest, KeepShortest:
		return true
	}
	return false
}

// lookAlikes finds pictures that are not byte-identical but look the same
// (resized, re-saved, re-compressed) by comparing perceptual hashes.
func (d *Doppel) lookAlikes(ctx context.Context, c rcl.Caller, fsName string, reps []*fileRec, copies map[*fileRec][]*fileRec, opt DoppelOptions) ([]DoppelGroup, error) {
	var imgs []*fileRec
	for _, r := range reps {
		if IsImage(r.Name) && r.Size <= opt.MaxImage {
			imgs = append(imgs, r)
		}
	}
	if len(imgs) > opt.MaxImages {
		imgs = imgs[:opt.MaxImages]
	}
	d.set(func(s *DoppelState) { s.Phase = "looking"; s.Hashed = 0; s.Files = len(imgs) })
	tmp, err := os.MkdirTemp(d.TempDir, "esl-doppel-")
	if err != nil {
		return nil, err
	}
	defer func() { _ = os.RemoveAll(tmp) }()

	type hashed struct {
		rec *fileRec
		h   uint64
	}
	var hsMu sync.Mutex
	var hs []hashed
	if err := Each(ctx, transferWorkers, imgs, func(i int, r *fileRec) {
		if h, ok := d.cache.Phash(fsName, r.Path, r.Size, r.ModTime); ok {
			hsMu.Lock()
			hs = append(hs, hashed{r, h})
			hsMu.Unlock()
			d.set(func(s *DoppelState) { s.Hashed++; s.Cached++ })
			return
		}
		local := filepath.Join(tmp, fmt.Sprintf("%d%s", i, strings.ToLower(path.Ext(r.Name))))
		_, err := c.Call(ctx, "operations/copyfile", rcl.Params{"srcFs": fsName, "srcRemote": r.Path, "dstFs": tmp, "dstRemote": filepath.Base(local)})
		if err != nil {
			if ctx.Err() == nil {
				d.set(func(s *DoppelState) { s.Skipped++ })
			}
			return
		}
		h, herr := PerceptualHashFile(local)
		_ = os.Remove(local)
		if herr != nil {
			d.set(func(s *DoppelState) { s.Skipped++ })
			return
		}
		d.cache.PutPhash(fsName, r.Path, r.Size, r.ModTime, h)
		hsMu.Lock()
		hs = append(hs, hashed{r, h})
		hsMu.Unlock()
		d.set(func(s *DoppelState) { s.Hashed++; s.Current = r.Path })
	}); err != nil {
		return nil, err
	}
	sort.Slice(hs, func(i, j int) bool { return hs[i].rec.Path < hs[j].rec.Path })

	// Union pictures within the threshold; a group needs 2+ distinct contents.
	parent := make([]int, len(hs))
	for i := range parent {
		parent[i] = i
	}
	var find func(int) int
	find = func(x int) int {
		for parent[x] != x {
			parent[x] = parent[parent[x]]
			x = parent[x]
		}
		return x
	}
	for i := range hs {
		if i%256 == 0 {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
		}
		for j := i + 1; j < len(hs); j++ {
			if Distance(hs[i].h, hs[j].h) <= opt.Threshold {
				parent[find(i)] = find(j)
			}
		}
	}
	clusters := map[int][]*fileRec{}
	for i := range hs {
		r := find(i)
		clusters[r] = append(clusters[r], copies[hs[i].rec]...)
	}
	var out []DoppelGroup
	roots := make([]int, 0, len(clusters))
	for r := range clusters {
		roots = append(roots, r)
	}
	sort.Ints(roots)
	for _, r := range roots {
		recs := clusters[r]
		if len(recs) < 2 || !hasDistinct(recs) {
			continue
		}
		g := makeGroup("visual", recs)
		SuggestKeep(g.Files, KeepLargest)
		g.Wasted = 0
		for _, f := range g.Files {
			if !f.Keep {
				g.Wasted += f.Size
			}
		}
		out = append(out, g)
	}
	return out, nil
}

// hasDistinct is true when the cluster holds more than one distinct content
// (otherwise the exact group already covers it).
func hasDistinct(recs []*fileRec) bool {
	seen := map[string]bool{}
	for _, f := range recs {
		k := f.hash
		if k == "" {
			k = "path:" + f.Path
		}
		seen[fmt.Sprintf("%d/%s", f.Size, k)] = true
	}
	return len(seen) > 1
}

// Stop cancels a scan.
func (d *Doppel) Stop() { d.job.Stop() }

// Wait blocks until the scan ends (tests).
func (d *Doppel) Wait() { d.job.Wait() }

// State returns scan progress.
func (d *Doppel) State() DoppelState { d.mu.Lock(); defer d.mu.Unlock(); return d.st }

// Groups returns the result with the keep rule applied.
func (d *Doppel) Groups(rule string) []DoppelGroup {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := make([]DoppelGroup, len(d.grp))
	for i, g := range d.grp {
		g.Files = append([]DoppelFile(nil), g.Files...)
		if rule != "" {
			SuggestKeep(g.Files, rule)
			g.Wasted = 0
			for _, f := range g.Files {
				if !f.Keep {
					g.Wasted += f.Size
				}
			}
		}
		out[i] = g
	}
	return out
}

// ErrWouldEmptyGroup stops a delete that would remove every copy of something.
var ErrWouldEmptyGroup = errors.New("that would delete every copy of a file; keep at least one in each group")

// ErrNotDuplicate is returned for a path that is not in the scan result.
var ErrNotDuplicate = errors.New("not a duplicate from the last scan")

// Remove deletes the given paths, but only ones the last scan found in a group,
// and never all of a group. It returns the bytes freed.
func (d *Doppel) Remove(ctx context.Context, c rcl.Caller, paths []string) (int64, error) {
	if len(paths) == 0 {
		return 0, errors.New("nothing selected")
	}
	d.mu.Lock()
	fsName := d.fs
	where := map[string]int{}
	for gi, g := range d.grp {
		for _, f := range g.Files {
			where[f.Path] = gi
		}
	}
	gone := map[string]bool{}
	for _, p := range paths {
		if _, ok := where[p]; !ok {
			d.mu.Unlock()
			return 0, fmt.Errorf("%w: %s", ErrNotDuplicate, p)
		}
		gone[p] = true
	}
	for gi, g := range d.grp {
		left := 0
		hit := false
		for _, f := range g.Files {
			if gone[f.Path] {
				hit = true
			} else {
				left++
			}
		}
		if hit && left == 0 {
			d.mu.Unlock()
			return 0, fmt.Errorf("%w (group %d)", ErrWouldEmptyGroup, gi+1)
		}
	}
	d.mu.Unlock()

	var freed int64
	var firstErr error
	for _, p := range paths {
		if err := Delete(ctx, c, fsName, p, false); err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("%s: %w", p, err)
			}
			continue
		}
		freed += d.forget(p)
	}
	return freed, firstErr
}

// forget removes a deleted file from the result; groups left with one file go.
func (d *Doppel) forget(p string) int64 {
	d.mu.Lock()
	defer d.mu.Unlock()
	var freed int64
	kept := d.grp[:0]
	for _, g := range d.grp {
		files := g.Files[:0:0]
		for _, f := range g.Files {
			if f.Path == p {
				freed = f.Size
				continue
			}
			files = append(files, f)
		}
		g.Files = files
		if len(files) > 1 {
			kept = append(kept, g)
		}
	}
	d.grp = kept
	d.st.Groups = len(kept)
	return freed
}
