//go:build windows && (amd64 || arm64)

package cfapi

import (
	"fmt"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	cldapi = windows.NewLazySystemDLL("cldapi.dll")

	procRegisterSyncRoot     = cldapi.NewProc("CfRegisterSyncRoot")
	procUnregisterSyncRoot   = cldapi.NewProc("CfUnregisterSyncRoot")
	procConnectSyncRoot      = cldapi.NewProc("CfConnectSyncRoot")
	procDisconnectSyncRoot   = cldapi.NewProc("CfDisconnectSyncRoot")
	procExecute              = cldapi.NewProc("CfExecute")
	procCreatePlaceholders   = cldapi.NewProc("CfCreatePlaceholders")
	procConvertToPlaceholder = cldapi.NewProc("CfConvertToPlaceholder")
	procUpdatePlaceholder    = cldapi.NewProc("CfUpdatePlaceholder")
	procHydratePlaceholder   = cldapi.NewProc("CfHydratePlaceholder")
	procDehydratePlaceholder = cldapi.NewProc("CfDehydratePlaceholder")
	procSetInSyncState       = cldapi.NewProc("CfSetInSyncState")
	procGetPlaceholderInfo   = cldapi.NewProc("CfGetPlaceholderInfo")

	ntdll                = windows.NewLazySystemDLL("ntdll.dll")
	procRtlSetCompatMode = ntdll.NewProc("RtlSetProcessPlaceholderCompatibilityMode")
)

// HRESULT is a failed Cloud Files call.
type HRESULT uint32

func (h HRESULT) Error() string {
	if h&0xffff0000 == 0x80070000 {
		return fmt.Sprintf("%s (0x%08X)", syscall.Errno(h&0xffff).Error(), uint32(h))
	}
	return fmt.Sprintf("Windows error 0x%08X", uint32(h))
}

// Unwrap exposes the Win32 error, so errors.Is(err, windows.ERROR_…) works.
func (h HRESULT) Unwrap() error {
	if h&0xffff0000 == 0x80070000 {
		return syscall.Errno(h & 0xffff)
	}
	return nil
}

// ErrNotPlaceholder is the answer for an ordinary file or folder.
const ErrNotPlaceholder = HRESULT(0x80070178) // ERROR_NOT_A_CLOUD_FILE

// Callers pass Go pointers converted to uintptr in the argument list. The
// directive makes those objects live on the heap, where they don't move,
// and keeps them alive for the call. Without it Windows could write into a
// stack that Go has since moved.
//
//go:uintptrescapes
//go:noinline
func call(p *windows.LazyProc, args ...uintptr) error {
	if err := p.Find(); err != nil {
		return fmt.Errorf("this version of Windows has no Cloud Files support: %w", err)
	}
	r, _, _ := p.Call(args...)
	if int32(r) < 0 {
		return fmt.Errorf("%s: %w", p.Name, HRESULT(uint32(r)))
	}
	return nil
}

// Available reports why the API can't be used, or nil.
func Available() error {
	if err := cldapi.Load(); err != nil {
		return fmt.Errorf("this version of Windows has no Cloud Files support (Windows 10 version 1709 or later is needed): %w", err)
	}
	return procConnectSyncRoot.Find()
}

// ExposePlaceholders lets this process see placeholders as they are.
// Windows hides that from most programs.
func ExposePlaceholders() {
	if procRtlSetCompatMode.Find() == nil {
		_, _, _ = procRtlSetCompatMode.Call(2) // PHCM_EXPOSE_PLACEHOLDERS
	}
}

func utf16(s string) (*uint16, error) { return windows.UTF16PtrFromString(s) }

// filetime converts to Windows' 100ns ticks since 1601.
func filetime(t time.Time) int64 {
	ft := windows.NsecToFiletime(t.UnixNano())
	return int64(ft.HighDateTime)<<32 | int64(ft.LowDateTime)
}

// Item is a placeholder to create or the new description of one.
type Item struct {
	Name     string
	Dir      bool
	Size     int64
	ModTime  time.Time
	Identity []byte
}

func metadata(it Item) fsMetadata {
	mod := it.ModTime
	if mod.IsZero() || mod.Year() < 1980 {
		mod = time.Now()
	}
	t := filetime(mod)
	m := fsMetadata{Basic: basicInfo{CreationTime: t, LastAccessTime: t, LastWriteTime: t, ChangeTime: t, FileAttributes: windows.FILE_ATTRIBUTE_NORMAL}, FileSize: it.Size}
	if it.Dir {
		m.Basic.FileAttributes, m.FileSize = windows.FILE_ATTRIBUTE_DIRECTORY, 0
	}
	return m
}

// notReached is what a result holds until Windows writes it, so an item it
// never got to doesn't count as made.
const notReached = int32(-0x7fffbffb) // E_FAIL

func infos(items []Item) ([]placeholderCreateInfo, []*uint16, error) {
	out := make([]placeholderCreateInfo, len(items))
	names := make([]*uint16, len(items))
	for i, it := range items {
		n, err := utf16(it.Name)
		if err != nil {
			return nil, nil, err
		}
		names[i] = n
		id := it.Identity
		if len(id) == 0 {
			id = []byte{0}
		}
		out[i] = placeholderCreateInfo{RelativeFileName: n, Metadata: metadata(it), FileIdentity: &id[0], FileIdentityLength: uint32(len(id)), Flags: createFlagMarkInSync, Result: notReached}
	}
	return out, names, nil
}

func results(a []placeholderCreateInfo) []error {
	out := make([]error, len(a))
	for i := range a {
		if a[i].Result < 0 {
			out[i] = HRESULT(uint32(a[i].Result))
		}
	}
	return out
}

// Register makes path a sync root, or updates its registration.
func Register(path, provider, version string, identity []byte, id windows.GUID) error {
	p, err := utf16(path)
	if err != nil {
		return err
	}
	name, err := utf16(provider)
	if err != nil {
		return err
	}
	ver, err := utf16(version)
	if err != nil {
		return err
	}
	reg := syncRegistration{ProviderName: name, ProviderVersion: ver, SyncRootIdentity: &identity[0], SyncRootIdentityLength: uint32(len(identity)), ProviderID: *(*[4]uint32)(unsafe.Pointer(&id))}
	reg.StructSize = uint32(unsafe.Sizeof(reg))
	pol := syncPolicies{
		// Progressive: a program gets the bytes it asks for as they arrive
		// while the rest of the file follows.
		HydrationPrimary: hydrationProgressive, HydrationModifier: hydrationAutoDehydrate,
		// Partial: folders are listed when they're first opened.
		PopulationPrimary: populationPartial,
	}
	pol.StructSize = uint32(unsafe.Sizeof(pol))
	return call(procRegisterSyncRoot, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&reg)), uintptr(unsafe.Pointer(&pol)), registerUpdate|registerMarkInSyncOnRoot)
}

// Unregister removes a sync root.
func Unregister(path string) error {
	p, err := utf16(path)
	if err != nil {
		return err
	}
	return call(procUnregisterSyncRoot, uintptr(unsafe.Pointer(p)))
}

// CreatePlaceholders adds items to dir. The second result has one entry per
// item, nil where it was created.
func CreatePlaceholders(dir string, items []Item) ([]error, error) {
	if len(items) == 0 {
		return nil, nil
	}
	d, err := utf16(dir)
	if err != nil {
		return nil, err
	}
	a, _, err := infos(items)
	if err != nil {
		return nil, err
	}
	var done uint32
	err = call(procCreatePlaceholders, uintptr(unsafe.Pointer(d)), uintptr(unsafe.Pointer(&a[0])), uintptr(len(a)), 0, uintptr(unsafe.Pointer(&done)))
	return results(a), err
}

// Convert turns an ordinary file or folder into a placeholder in sync.
func Convert(h windows.Handle, identity []byte) error {
	return call(procConvertToPlaceholder, uintptr(h), uintptr(unsafe.Pointer(&identity[0])), uintptr(len(identity)), convertMarkInSync, 0, 0)
}

// Replace gives an in-sync placeholder a new size and time and releases its
// content. Windows refuses if it isn't in sync.
func Replace(h windows.Handle, it Item) error {
	m := metadata(it)
	return call(procUpdatePlaceholder, uintptr(h), uintptr(unsafe.Pointer(&m)), 0, 0, 0, 0, updateVerifyInSync|updateMarkInSync|updateDehydrate, 0, 0)
}

// StopPopulating marks a folder placeholder as complete, so Windows no longer
// asks for its contents.
func StopPopulating(h windows.Handle) error {
	return call(procUpdatePlaceholder, uintptr(h), 0, 0, 0, 0, 0, updateDisablePopulation, 0, 0)
}

// SetInSync marks a placeholder as having nothing left to upload.
func SetInSync(h windows.Handle) error {
	return call(procSetInSyncState, uintptr(h), InSync, 0, 0)
}

// Hydrate downloads a placeholder's whole content.
func Hydrate(h windows.Handle) error {
	return call(procHydratePlaceholder, uintptr(h), 0, ^uintptr(0) /* CF_EOF */, 0, 0)
}

// Dehydrate releases a placeholder's local content.
func Dehydrate(h windows.Handle) error {
	return call(procDehydratePlaceholder, uintptr(h), 0, ^uintptr(0), 0, 0)
}

// Info is a placeholder's state.
type Info struct {
	OnDiskSize int64
	InSync     bool
	Pin        uint32
}

// PlaceholderInfo reads h's state; ErrNotPlaceholder for ordinary items.
func PlaceholderInfo(h windows.Handle) (Info, error) {
	// Room for the structure and the largest identity.
	var buf [(4096 + 128) / 8]uint64
	var n uint32
	err := call(procGetPlaceholderInfo, uintptr(h), placeholderInfoStandard, uintptr(unsafe.Pointer(&buf[0])), unsafe.Sizeof(buf), uintptr(unsafe.Pointer(&n)))
	if err != nil {
		return Info{}, err
	}
	s := (*standardInfo)(unsafe.Pointer(&buf[0]))
	return Info{OnDiskSize: s.OnDiskDataSize, InSync: s.InSyncState == InSync, Pin: s.PinState}, nil
}

// ---- callbacks ----

// Request identifies one callback, to answer it later.
type Request struct {
	connection  int64
	transferKey int64
	requestKey  int64
}

// Key identifies the transfer a request belongs to.
func (r Request) Key() int64 { return r.transferKey }

// Event is a copy of a callback: Windows' own memory is only valid while the
// callback runs.
type Event struct {
	Type uint32
	Request
	// Path is the item's full path with its drive ("C:\Users\…").
	Path  string
	Flags uint32
	// FetchData: the range needed.
	Offset, Length int64
	// FileSize is the size of the file the callback is about.
	FileSize int64
	// Rename: the new full path. RenameCompletion: the old one.
	Target string
}

// Handler receives callbacks on Windows' own threads. It must return at once.
type Handler func(Event)

var (
	handlersMu sync.RWMutex
	handlers   = map[uintptr]Handler{}
	nextID     uintptr

	trampolines     map[uint32]uintptr
	trampolinesOnce sync.Once
)

var callbackTypes = []uint32{CallbackFetchData, CallbackCancelFetchData, CallbackFetchPlaceholders, CallbackNotifyDelete, CallbackNotifyDeleteCompletion, CallbackNotifyRename, CallbackNotifyRenameCompletion}

// NewCallback entries are never freed, so there is one per type for the
// whole process; the connection's context says whose it is.
func makeTrampolines() {
	trampolines = map[uint32]uintptr{}
	for _, t := range callbackTypes {
		typ := t
		trampolines[typ] = windows.NewCallback(func(info *callbackInfo, params unsafe.Pointer) uintptr {
			dispatch(typ, info, params)
			return 0
		})
	}
}

func fullPath(volume, normalized *uint16) string {
	n := windows.UTF16PtrToString(normalized)
	if n == "" {
		return ""
	}
	if len(n) > 1 && n[1] == ':' {
		return n
	}
	return windows.UTF16PtrToString(volume) + n
}

func dispatch(typ uint32, info *callbackInfo, params unsafe.Pointer) {
	handlersMu.RLock()
	h := handlers[info.CallbackContext]
	handlersMu.RUnlock()
	if h == nil {
		return
	}
	ev := Event{Type: typ, FileSize: info.FileSize, Request: Request{connection: info.ConnectionKey, transferKey: info.TransferKey, requestKey: info.RequestKey}, Path: fullPath(info.VolumeDosName, info.NormalizedPath)}
	switch typ {
	case CallbackFetchData:
		p := (*fetchDataParams)(params)
		ev.Flags, ev.Offset, ev.Length = p.Flags, p.RequiredFileOffset, p.RequiredLength
	case CallbackCancelFetchData:
		p := (*cancelParams)(params)
		ev.Flags, ev.Offset, ev.Length = p.Flags, p.FileOffset, p.Length
	case CallbackNotifyDelete, CallbackNotifyDeleteCompletion, CallbackFetchPlaceholders:
		ev.Flags = (*flagParams)(params).Flags
	case CallbackNotifyRename:
		p := (*renameParams)(params)
		ev.Flags, ev.Target = p.Flags, fullPath(info.VolumeDosName, p.TargetPath)
	case CallbackNotifyRenameCompletion:
		p := (*renameCompletionParams)(params)
		ev.Flags, ev.Target = p.Flags, fullPath(info.VolumeDosName, p.SourcePath)
	}
	h(ev)
}

// Connection is a live link to a sync root.
type Connection struct {
	key   int64
	id    uintptr
	table []callbackRegistration
}

// Connect starts receiving callbacks for the sync root at path.
func Connect(path string, h Handler) (*Connection, error) {
	trampolinesOnce.Do(makeTrampolines)
	p, err := utf16(path)
	if err != nil {
		return nil, err
	}
	handlersMu.Lock()
	nextID++
	c := &Connection{id: nextID}
	handlers[c.id] = h
	handlersMu.Unlock()
	for _, t := range callbackTypes {
		c.table = append(c.table, callbackRegistration{Type: t, Callback: trampolines[t]})
	}
	c.table = append(c.table, callbackRegistration{Type: callbackNone})
	if err := call(procConnectSyncRoot, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&c.table[0])), c.id, connectRequireFullPath, uintptr(unsafe.Pointer(&c.key))); err != nil {
		c.forget()
		return nil, err
	}
	return c, nil
}

func (c *Connection) forget() {
	handlersMu.Lock()
	defer handlersMu.Unlock()
	delete(handlers, c.id)
}

// Close disconnects. Programs waiting on a download get an error.
func (c *Connection) Close() error {
	err := call(procDisconnectSyncRoot, uintptr(c.key))
	c.forget()
	return err
}

// ---- answers ----

func execute(r Request, typ uint32, params unsafe.Pointer) error {
	oi := operationInfo{Type: typ, ConnectionKey: r.connection, TransferKey: r.transferKey, RequestKey: r.requestKey}
	oi.StructSize = uint32(unsafe.Sizeof(oi))
	return call(procExecute, uintptr(unsafe.Pointer(&oi)), uintptr(params))
}

var emptyByte byte

// Transfer hands Windows part of a file.
func Transfer(r Request, offset int64, data []byte) error {
	op := transferDataOp{Buffer: &data[0], Offset: offset, Length: int64(len(data))}
	op.ParamSize = uint32(unsafe.Sizeof(op))
	return execute(r, opTransferData, unsafe.Pointer(&op))
}

// FailTransfer tells Windows a range couldn't be read.
func FailTransfer(r Request, offset, length int64, status windows.NTStatus) error {
	op := transferDataOp{CompletionStatus: uint32(status), Buffer: &emptyByte, Offset: offset, Length: length}
	op.ParamSize = uint32(unsafe.Sizeof(op))
	return execute(r, opTransferData, unsafe.Pointer(&op))
}

// TransferPlaceholders answers a request for a folder's contents. The result
// has one entry per item, nil where it now exists because of this call.
func TransferPlaceholders(r Request, items []Item, status windows.NTStatus) ([]error, error) {
	op := transferPlaceholdersOp{CompletionStatus: uint32(status)}
	var a []placeholderCreateInfo
	if status == windows.STATUS_SUCCESS {
		var err error
		if a, _, err = infos(items); err != nil {
			return nil, err
		}
		// The folder is complete: later changes are pushed to it.
		op.Flags = transferPlaceholdersDisableOnDemandPopulation
		op.PlaceholderTotalCount = int64(len(a))
		op.PlaceholderCount = uint32(len(a))
		if len(a) > 0 {
			op.PlaceholderArray = &a[0]
		}
	}
	op.ParamSize = uint32(unsafe.Sizeof(op))
	err := execute(r, opTransferPlaceholders, unsafe.Pointer(&op))
	return results(a), err
}

func ack(r Request, typ uint32, status windows.NTStatus) error {
	op := ackOp{CompletionStatus: uint32(status)}
	op.ParamSize = uint32(unsafe.Sizeof(op))
	return execute(r, typ, unsafe.Pointer(&op))
}

// AckDelete allows (STATUS_SUCCESS) or refuses a delete.
func AckDelete(r Request, status windows.NTStatus) error { return ack(r, opAckDelete, status) }

// AckRename allows or refuses a rename or move.
func AckRename(r Request, status windows.NTStatus) error { return ack(r, opAckRename, status) }
