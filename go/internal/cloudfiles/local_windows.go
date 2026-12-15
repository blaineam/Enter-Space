//go:build windows && (amd64 || arm64)

package cloudfiles

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/cfapi"
	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

// Attributes golang.org/x/sys doesn't name.
const (
	attrPinned             = 0x00080000
	attrUnpinned           = 0x00100000
	attrRecallOnDataAccess = 0x00400000
)

const shareAll = windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE

// folder implements engine.Local over a sync root.
type folder struct {
	root string // long form, no trailing separator

	mu sync.Mutex
	// ours counts the paths this process is deleting or renaming, so the
	// callbacks Windows sends about them aren't taken for the user's.
	ours map[string]int
}

func newFolder(root string) *folder { return &folder{root: root, ours: map[string]int{}} }

func (f *folder) abs(rel string) string {
	if rel == "" {
		return f.root
	}
	return f.root + `\` + strings.ReplaceAll(rel, "/", `\`)
}

// long lifts Windows' 260 character limit.
func long(p string) string {
	if strings.HasPrefix(p, `\\`) {
		return p
	}
	return `\\?\` + p
}

func longPtr(p string) (*uint16, error) { return windows.UTF16PtrFromString(long(p)) }

// rel turns a full path from a callback into a path in the drive. Windows
// passes on whatever form the calling program used, which can include short
// names (RUNNER~1), so a path that doesn't match is expanded and tried again.
func (f *folder) rel(full string) (string, bool) {
	full = strings.TrimPrefix(full, `\\?\`)
	if r, ok := relativeTo(f.root, full); ok {
		return r, true
	}
	if !strings.Contains(full, "~") {
		return "", false
	}
	return relativeTo(f.root, expand(full, longName))
}

func (f *folder) own(rels ...string) (done func()) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, r := range rels {
		f.ours[strings.ToLower(r)]++
	}
	return func() {
		f.mu.Lock()
		defer f.mu.Unlock()
		for _, r := range rels {
			k := strings.ToLower(r)
			if f.ours[k]--; f.ours[k] <= 0 {
				delete(f.ours, k)
			}
		}
	}
}

func (f *folder) isOurs(rel string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.ours[strings.ToLower(rel)] > 0
}

// translate maps Windows' reasons to the engine's.
func translate(err error) error {
	switch {
	case err == nil:
		return nil
	case errors.Is(err, windows.ERROR_SHARING_VIOLATION), errors.Is(err, windows.ERROR_LOCK_VIOLATION), errors.Is(err, windows.ERROR_USER_MAPPED_FILE):
		return fmt.Errorf("%w (%v)", engine.ErrBusy, err)
	case errors.Is(err, windows.ERROR_DIR_NOT_EMPTY):
		return fmt.Errorf("%w (%v)", engine.ErrChanged, err)
	}
	return err
}

func openPath(p string, access, share, flags uint32) (windows.Handle, error) {
	ptr, err := longPtr(p)
	if err != nil {
		return 0, err
	}
	h, err := windows.CreateFile(ptr, access, share, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS|flags, 0)
	if err != nil {
		return 0, translate(&os.PathError{Op: "open", Path: p, Err: err})
	}
	return h, nil
}

type fileData struct {
	name  string
	attrs uint32
	size  int64
	mod   time.Time
}

func describe(d *windows.Win32finddata) fileData {
	return fileData{
		name: windows.UTF16ToString(d.FileName[:]), attrs: d.FileAttributes,
		size: int64(d.FileSizeHigh)<<32 | int64(d.FileSizeLow),
		mod:  time.Unix(0, d.LastWriteTime.Nanoseconds()),
	}
}

// entry completes what a directory listing said with the placeholder state.
// ok is false for things that aren't synced (links and junctions).
func (f *folder) entry(full string, d fileData) (engine.Entry, bool, error) {
	e := engine.Entry{Name: d.name, Dir: d.attrs&windows.FILE_ATTRIBUTE_DIRECTORY != 0, Size: d.size, ModTime: d.mod}
	if e.Dir {
		e.Size = 0
	}
	switch {
	case d.attrs&attrPinned != 0:
		e.Pin = engine.PinKeep
	case d.attrs&attrUnpinned != 0:
		e.Pin = engine.PinOnline
	}
	h, err := openPath(full, windows.FILE_READ_ATTRIBUTES, shareAll, windows.FILE_FLAG_OPEN_REPARSE_POINT)
	if err != nil {
		return e, false, err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	info, err := cfapi.PlaceholderInfo(h)
	switch {
	case errors.Is(err, cfapi.ErrNotPlaceholder):
		if d.attrs&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
			return e, false, nil
		}
		e.State, e.OnDisk, e.HasData = engine.StateNew, true, e.Size > 0
	case err != nil:
		return e, false, err
	default:
		e.State = engine.StateModified
		if info.InSync {
			e.State = engine.StateSynced
		}
		e.HasData = info.OnDiskSize > 0
		e.OnDisk = e.Dir || d.attrs&attrRecallOnDataAccess == 0
	}
	return e, true, nil
}

func (f *folder) find(full string) (windows.Handle, windows.Win32finddata, error) {
	var d windows.Win32finddata
	ptr, err := longPtr(full)
	if err != nil {
		return 0, d, err
	}
	h, err := windows.FindFirstFile(ptr, &d)
	return h, d, err
}

func (f *folder) List(dir string) ([]engine.Entry, error) {
	full := f.abs(dir)
	h, d, err := f.find(full + `\*`)
	if errors.Is(err, windows.ERROR_FILE_NOT_FOUND) || errors.Is(err, windows.ERROR_NO_MORE_FILES) {
		return nil, nil
	}
	if err != nil {
		return nil, &os.PathError{Op: "list", Path: full, Err: err}
	}
	defer func() { _ = windows.FindClose(h) }()
	var out []engine.Entry
	for {
		x := describe(&d)
		if x.name != "." && x.name != ".." {
			e, ok, err := f.entry(full+`\`+x.name, x)
			switch {
			case errors.Is(err, fs.ErrNotExist):
			case err != nil:
				// Never report a partial listing: what's left out would
				// look as if it weren't here.
				return nil, err
			case ok:
				out = append(out, e)
			}
		}
		if err := windows.FindNextFile(h, &d); err != nil {
			if errors.Is(err, windows.ERROR_NO_MORE_FILES) {
				return out, nil
			}
			return nil, &os.PathError{Op: "list", Path: full, Err: err}
		}
	}
}

func (f *folder) Stat(rel string) (engine.Entry, bool, error) {
	full := f.abs(rel)
	h, d, err := f.find(full)
	if errors.Is(err, windows.ERROR_FILE_NOT_FOUND) || errors.Is(err, windows.ERROR_PATH_NOT_FOUND) {
		// Only meaningful if the drive's own folder is there: a delete is
		// sent to the server because of this answer.
		root, perr := longPtr(f.root)
		if perr == nil {
			_, perr = windows.GetFileAttributes(root)
		}
		if perr != nil {
			return engine.Entry{}, false, fmt.Errorf("the drive's folder can't be read: %w", perr)
		}
		return engine.Entry{}, false, nil
	}
	if err != nil {
		return engine.Entry{}, false, &os.PathError{Op: "stat", Path: full, Err: err}
	}
	_ = windows.FindClose(h)
	return f.entry(full, describe(&d))
}

func toItem(p engine.Placeholder) cfapi.Item {
	// The identity is required for files; the records hold what matters.
	id := []byte(p.Name)
	if len(id) > 4096 {
		id = id[:4096]
	}
	return cfapi.Item{Name: p.Name, Dir: p.Dir, Size: p.Size, ModTime: p.ModTime, Identity: id}
}

func exists(err error) bool {
	return errors.Is(err, windows.ERROR_ALREADY_EXISTS) || errors.Is(err, windows.ERROR_FILE_EXISTS)
}

func (f *folder) Create(dir string, items []engine.Placeholder) ([]bool, error) {
	const batch = 500
	made := make([]bool, 0, len(items))
	for len(items) > 0 {
		n := min(batch, len(items))
		cs := make([]cfapi.Item, n)
		for i, p := range items[:n] {
			cs[i] = toItem(p)
		}
		each, err := cfapi.CreatePlaceholders(f.abs(dir), cs)
		bad := 0
		for i := range cs {
			var e error
			if i < len(each) {
				e = each[i]
			}
			made = append(made, i < len(each) && e == nil)
			if e != nil && !exists(e) {
				bad++
				err = fmt.Errorf("creating %q: %w", cs[i].Name, e)
			}
		}
		if err != nil && (bad > 0 || !exists(err)) {
			return nil, translate(err)
		}
		items = items[n:]
	}
	return made, nil
}

// guard opens rel so that nothing else can touch it, and checks it is still
// in sync. What happens while the handle is open is therefore atomic.
func (f *folder) guard(rel string, access uint32) (windows.Handle, windows.ByHandleFileInformation, error) {
	var bh windows.ByHandleFileInformation
	h, err := openPath(f.abs(rel), access|windows.FILE_READ_ATTRIBUTES, 0, 0)
	if err != nil {
		return 0, bh, err
	}
	info, err := cfapi.PlaceholderInfo(h)
	if err == nil && !info.InSync {
		err = engine.ErrChanged
	}
	if errors.Is(err, cfapi.ErrNotPlaceholder) {
		err = engine.ErrChanged
	}
	if err == nil {
		err = windows.GetFileInformationByHandle(h, &bh)
	}
	if err != nil {
		_ = windows.CloseHandle(h)
		return 0, bh, err
	}
	return h, bh, nil
}

func (f *folder) Refresh(rel string, p engine.Placeholder) error {
	h, _, err := f.guard(rel, windows.GENERIC_READ|windows.GENERIC_WRITE)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	return translate(cfapi.Replace(h, toItem(p)))
}

func (f *folder) Evict(rel string) error {
	if rel == "" {
		return errors.New("the drive's own folder is never removed")
	}
	st, ok, err := f.Stat(rel)
	if err != nil || !ok {
		return err
	}
	defer f.own(rel)()
	if st.Dir {
		if st.State == engine.StateNew {
			return engine.ErrChanged
		}
		full := f.abs(rel)
		// A folder never opened would otherwise ask for its contents now.
		if h, err := openPath(full, windows.FILE_READ_ATTRIBUTES|windows.FILE_WRITE_ATTRIBUTES|windows.FILE_WRITE_DATA, shareAll, 0); err == nil {
			_ = cfapi.StopPopulating(h)
			_ = windows.CloseHandle(h)
		}
		ptr, err := longPtr(full)
		if err != nil {
			return err
		}
		return translate(windows.RemoveDirectory(ptr)) // only if empty
	}
	h, _, err := f.guard(rel, windows.DELETE)
	if err != nil {
		return err
	}
	del := byte(1)
	err = windows.SetFileInformationByHandle(h, windows.FileDispositionInfo, &del, uint32(unsafe.Sizeof(del)))
	if cerr := windows.CloseHandle(h); err == nil {
		err = cerr
	}
	return translate(err)
}

type source struct{ *os.File }

func stampOf(bh windows.ByHandleFileInformation) engine.Stamp {
	return engine.Stamp{
		Size:    int64(bh.FileSizeHigh)<<32 | int64(bh.FileSizeLow),
		ModTime: bh.LastWriteTime.Nanoseconds(),
	}
}

func (f *folder) Open(rel string) (engine.Source, error) {
	// No FILE_SHARE_WRITE: this fails while anyone is writing, and nobody
	// can start until the upload has finished.
	h, err := openPath(f.abs(rel), windows.GENERIC_READ, windows.FILE_SHARE_READ|windows.FILE_SHARE_DELETE, windows.FILE_FLAG_SEQUENTIAL_SCAN)
	if err != nil {
		return engine.Source{}, err
	}
	var bh windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &bh); err != nil {
		_ = windows.CloseHandle(h)
		return engine.Source{}, err
	}
	s := stampOf(bh)
	var r io.ReadCloser = source{os.NewFile(uintptr(h), f.abs(rel))}
	return engine.Source{ReadCloser: r, Size: s.Size, ModTime: time.Unix(0, s.ModTime), Stamp: s}, nil
}

func (f *folder) Commit(rel string, stamp engine.Stamp) error {
	h, err := openPath(f.abs(rel), windows.GENERIC_READ|windows.GENERIC_WRITE, windows.FILE_SHARE_READ, 0)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	var bh windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &bh); err != nil {
		return err
	}
	if stampOf(bh) != stamp {
		return engine.ErrChanged
	}
	return translate(markSynced(h, rel))
}

func markSynced(h windows.Handle, rel string) error {
	_, err := cfapi.PlaceholderInfo(h)
	switch {
	case errors.Is(err, cfapi.ErrNotPlaceholder):
		return cfapi.Convert(h, toItem(engine.Placeholder{Name: filepath.Base(rel)}).Identity)
	case err != nil:
		return err
	}
	return cfapi.SetInSync(h)
}

func (f *folder) CommitDir(rel string) error {
	h, err := openPath(f.abs(rel), windows.FILE_READ_ATTRIBUTES|windows.FILE_WRITE_ATTRIBUTES|windows.FILE_WRITE_DATA, shareAll, 0)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	return translate(markSynced(h, rel))
}

func (f *folder) MoveAside(rel, newName string) error {
	to := newName
	if i := strings.LastIndex(rel, "/"); i >= 0 {
		to = rel[:i+1] + newName
	}
	from, err := longPtr(f.abs(rel))
	if err != nil {
		return err
	}
	dst, err := longPtr(f.abs(to))
	if err != nil {
		return err
	}
	defer f.own(rel, to)()
	return translate(windows.MoveFileEx(from, dst, 0)) // never replaces
}

func (f *folder) Download(rel string) error {
	h, err := openPath(f.abs(rel), windows.GENERIC_READ, shareAll, 0)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	return translate(cfapi.Hydrate(h))
}

func (f *folder) Release(rel string) error {
	h, _, err := f.guard(rel, windows.GENERIC_READ|windows.GENERIC_WRITE)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	return translate(cfapi.Dehydrate(h))
}
