//go:build windows

package desktop

import (
	"errors"
	"syscall"
	"unsafe"
)

// APPMODEL_ERROR_NO_PACKAGE: the process has no package identity.
const errNoPackage syscall.Errno = 15700

// Packaged reports whether this is the Microsoft Store (MSIX) build. Such a build can't use a
// Run-key entry (Windows redirects its registry writes), so it starts at sign-in through the
// package's startup task, which the user turns on in Settings.
func Packaged() bool {
	proc := syscall.NewLazyDLL("kernel32.dll").NewProc("GetCurrentPackageFullName")
	var n uint32
	r, _, _ := proc.Call(uintptr(unsafe.Pointer(&n)), 0)
	return !errors.Is(syscall.Errno(r), errNoPackage)
}
