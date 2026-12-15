//go:build windows && (amd64 || arm64)

package cfapi

// Explorer only shows a sync root's cloud status, "Free up space" and
// "Always keep on this device" if the folder is also registered through the
// Windows Runtime's StorageProviderSyncRootManager. There is no Win32
// equivalent, so this calls it directly. The interface IDs and method order
// below were read from Windows.Storage.winmd and Windows.Security.winmd on
// Windows 11; shell_windows_test.go runs them against real Windows.

import (
	"errors"
	"fmt"
	"runtime"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// ShellRoot is a sync root as Explorer sees it.
type ShellRoot struct {
	// ID is "provider!user SID!unique", and Path an existing folder.
	ID, Path, Name, Icon, Version string
}

var (
	combase                    = windows.NewLazySystemDLL("combase.dll")
	procRoInitialize           = combase.NewProc("RoInitialize")
	procRoUninitialize         = combase.NewProc("RoUninitialize")
	procRoGetActivationFactory = combase.NewProc("RoGetActivationFactory")
	procRoActivateInstance     = combase.NewProc("RoActivateInstance")
	procWindowsCreateString    = combase.NewProc("WindowsCreateString")
	procWindowsDeleteString    = combase.NewProc("WindowsDeleteString")

	iidAsyncInfo            = windows.GUID{Data1: 0x00000036, Data4: [8]byte{0xc0, 0, 0, 0, 0, 0, 0, 0x46}}
	iidStorageFolder        = windows.GUID{Data1: 0x72d1cb78, Data2: 0xb3ef, Data3: 0x4f75, Data4: [8]byte{0xa8, 0x0b, 0x6f, 0xd9, 0xda, 0xe2, 0x94, 0x4b}}
	iidStorageFolderStatics = windows.GUID{Data1: 0x08f327ff, Data2: 0x85d5, Data3: 0x48b9, Data4: [8]byte{0xae, 0xe9, 0x28, 0x51, 0x1e, 0x33, 0x9f, 0x9f}}
	iidSyncRootInfo         = windows.GUID{Data1: 0x7c1305c4, Data2: 0x99f9, Data3: 0x41ac, Data4: [8]byte{0x89, 0x04, 0xab, 0x05, 0x5d, 0x65, 0x49, 0x26}}
	iidSyncRootManager      = windows.GUID{Data1: 0x3e99fbbf, Data2: 0x8fe3, Data3: 0x4b40, Data4: [8]byte{0xab, 0xc7, 0xf6, 0xfc, 0x3d, 0x74, 0xc9, 0x8e}}
	iidCryptoBufferStatics  = windows.GUID{Data1: 0x320b7e22, Data2: 0x3cb0, Data3: 0x4cdf, Data4: [8]byte{0x86, 0x63, 0x1d, 0x28, 0x91, 0x00, 0x65, 0xeb}}
)

// Method positions: IUnknown takes 0–2 and IInspectable 3–5.
const (
	slotQueryInterface = 0
	slotRelease        = 2

	slotGetFolderFromPath   = 6 // IStorageFolderStatics
	slotCreateFromByteArray = 9 // ICryptographicBufferStatics
	slotRegister            = 6 // IStorageProviderSyncRootManagerStatics
	slotUnregister          = 7
	slotAsyncStatus         = 7 // IAsyncInfo
	slotAsyncErrorCode      = 8
	slotAsyncGetResults     = 8 // IAsyncOperation<T>

	// IStorageProviderSyncRootInfo
	slotPutID                = 7
	slotPutContext           = 9
	slotPutPath              = 11
	slotPutDisplayName       = 13
	slotPutIcon              = 15
	slotPutHydration         = 17
	slotPutHydrationModifier = 19
	slotPutPopulation        = 21
	slotPutInSync            = 23
	slotPutHardlink          = 25
	slotPutSiblings          = 27
	slotPutVersion           = 29
	slotPutAllowPinning      = 33
)

type comObject struct{ vtbl *[64]uintptr }

// invoke calls method slot of o. As with call, pointers passed as uintptr
// must stay put and alive for the length of the call.
//
//go:uintptrescapes
//go:noinline
func (o *comObject) invoke(slot int, args ...uintptr) error {
	r, _, _ := syscall.SyscallN(o.vtbl[slot], append([]uintptr{uintptr(unsafe.Pointer(o))}, args...)...)
	if int32(r) < 0 {
		return HRESULT(uint32(r))
	}
	return nil
}

func (o *comObject) release() {
	_, _, _ = syscall.SyscallN(o.vtbl[slotRelease], uintptr(unsafe.Pointer(o)))
}

func (o *comObject) query(iid *windows.GUID) (*comObject, error) {
	out := new(*comObject)
	if err := o.invoke(slotQueryInterface, uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(out))); err != nil {
		return nil, err
	}
	return *out, nil
}

type hstring uintptr

func newHString(s string) (hstring, error) {
	u, err := windows.UTF16FromString(s)
	if err != nil {
		return 0, err
	}
	out := new(hstring)
	if err := call(procWindowsCreateString, uintptr(unsafe.Pointer(&u[0])), uintptr(len(u)-1), uintptr(unsafe.Pointer(out))); err != nil {
		return 0, err
	}
	return *out, nil
}

func (h hstring) free() { _, _, _ = procWindowsDeleteString.Call(uintptr(h)) }

func factory(class string, iid *windows.GUID) (*comObject, error) {
	name, err := newHString(class)
	if err != nil {
		return nil, err
	}
	defer name.free()
	out := new(*comObject)
	if err := call(procRoGetActivationFactory, uintptr(name), uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(out))); err != nil {
		return nil, fmt.Errorf("%s: %w", class, err)
	}
	return *out, nil
}

// inRuntime runs f on a thread with the Windows Runtime started.
func inRuntime(f func() error) error {
	if err := procRoInitialize.Find(); err != nil {
		return err
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	const multiThreaded, changedMode = 1, 0x80010106
	r, _, _ := procRoInitialize.Call(multiThreaded)
	switch {
	case int32(r) >= 0:
		defer func() { _, _, _ = procRoUninitialize.Call() }()
	case uint32(r) != changedMode: // already started another way is fine
		return HRESULT(uint32(r))
	}
	return f()
}

// storageFolder gets the runtime's object for a folder.
func storageFolder(path string) (*comObject, error) {
	statics, err := factory("Windows.Storage.StorageFolder", &iidStorageFolderStatics)
	if err != nil {
		return nil, err
	}
	defer statics.release()
	h, err := newHString(path)
	if err != nil {
		return nil, err
	}
	defer h.free()
	op := new(*comObject)
	if err := statics.invoke(slotGetFolderFromPath, uintptr(h), uintptr(unsafe.Pointer(op))); err != nil {
		return nil, err
	}
	defer (*op).release()
	info, err := (*op).query(&iidAsyncInfo)
	if err != nil {
		return nil, err
	}
	defer info.release()
	const started, completed = 0, 1
	status := new(int32)
	for deadline := time.Now().Add(30 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if err := info.invoke(slotAsyncStatus, uintptr(unsafe.Pointer(status))); err != nil {
			return nil, err
		}
		if *status != started {
			break
		}
		if time.Now().After(deadline) {
			return nil, errors.New("Windows didn't open the folder in time")
		}
	}
	if *status != completed {
		code := new(uint32)
		if err := info.invoke(slotAsyncErrorCode, uintptr(unsafe.Pointer(code))); err != nil {
			return nil, err
		}
		return nil, fmt.Errorf("opening %s: %w", path, HRESULT(*code))
	}
	result := new(*comObject)
	if err := (*op).invoke(slotAsyncGetResults, uintptr(unsafe.Pointer(result))); err != nil {
		return nil, err
	}
	defer (*result).release()
	return (*result).query(&iidStorageFolder)
}

// buffer copies b into a runtime buffer.
func buffer(b []byte) (*comObject, error) {
	statics, err := factory("Windows.Security.Cryptography.CryptographicBuffer", &iidCryptoBufferStatics)
	if err != nil {
		return nil, err
	}
	defer statics.release()
	out := new(*comObject)
	if err := statics.invoke(slotCreateFromByteArray, uintptr(len(b)), uintptr(unsafe.Pointer(&b[0])), uintptr(unsafe.Pointer(out))); err != nil {
		return nil, err
	}
	return *out, nil
}

// RegisterShell registers r with Explorer, or updates it.
func RegisterShell(r ShellRoot) error {
	return inRuntime(func() error {
		class, err := newHString("Windows.Storage.Provider.StorageProviderSyncRootInfo")
		if err != nil {
			return err
		}
		defer class.free()
		made := new(*comObject)
		if err := call(procRoActivateInstance, uintptr(class), uintptr(unsafe.Pointer(made))); err != nil {
			return err
		}
		defer (*made).release()
		info, err := (*made).query(&iidSyncRootInfo)
		if err != nil {
			return err
		}
		defer info.release()

		folder, err := storageFolder(r.Path)
		if err != nil {
			return err
		}
		defer folder.release()
		identity, err := buffer([]byte(r.ID))
		if err != nil {
			return err
		}
		defer identity.release()

		text := func(slot int, s string) error {
			h, err := newHString(s)
			if err != nil {
				return err
			}
			defer h.free()
			return info.invoke(slot, uintptr(h))
		}
		const (
			progressive, autoDehydrate = 1, 4
			populationFull             = 1 // our own registration sets "partial" afterwards
			inSyncDefault, noHardlinks = 0, 0
		)
		for _, step := range []func() error{
			func() error { return text(slotPutID, r.ID) },
			func() error { return info.invoke(slotPutContext, uintptr(unsafe.Pointer(identity))) },
			func() error { return info.invoke(slotPutPath, uintptr(unsafe.Pointer(folder))) },
			func() error { return text(slotPutDisplayName, r.Name) },
			func() error { return text(slotPutIcon, r.Icon) },
			func() error { return info.invoke(slotPutHydration, progressive) },
			func() error { return info.invoke(slotPutHydrationModifier, autoDehydrate) },
			func() error { return info.invoke(slotPutPopulation, populationFull) },
			func() error { return info.invoke(slotPutInSync, inSyncDefault) },
			func() error { return info.invoke(slotPutHardlink, noHardlinks) },
			func() error { return info.invoke(slotPutSiblings, 0) },
			func() error { return text(slotPutVersion, r.Version) },
			func() error { return info.invoke(slotPutAllowPinning, 1) },
		} {
			if err := step(); err != nil {
				return fmt.Errorf("describing the drive to Explorer: %w", err)
			}
		}
		manager, err := factory("Windows.Storage.Provider.StorageProviderSyncRootManager", &iidSyncRootManager)
		if err != nil {
			return err
		}
		defer manager.release()
		if err := manager.invoke(slotRegister, uintptr(unsafe.Pointer(info))); err != nil {
			return fmt.Errorf("registering with Explorer: %w", err)
		}
		return nil
	})
}

// UnregisterShell removes Explorer's registration of id.
func UnregisterShell(id string) error {
	return inRuntime(func() error {
		manager, err := factory("Windows.Storage.Provider.StorageProviderSyncRootManager", &iidSyncRootManager)
		if err != nil {
			return err
		}
		defer manager.release()
		h, err := newHString(id)
		if err != nil {
			return err
		}
		defer h.free()
		return manager.invoke(slotUnregister, uintptr(h))
	})
}
