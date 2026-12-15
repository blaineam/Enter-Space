//go:build windows && (amd64 || arm64)

package cloudfiles

import (
	"path"
	"strings"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

// watcher reports which folders of a drive have changed.
type watcher struct {
	h    windows.Handle
	done chan struct{}
	once sync.Once
	stop chan struct{}
}

// watch calls changed with the folder of each change, or all=true when too
// much happened to say.
func watch(root string, changed func(dir string, all bool)) (*watcher, error) {
	h, err := openPath(root, windows.FILE_LIST_DIRECTORY, shareAll, 0)
	if err != nil {
		return nil, err
	}
	w := &watcher{h: h, done: make(chan struct{}), stop: make(chan struct{})}
	go func() {
		defer close(w.done)
		buf := make([]uint64, 8192) // 64 KiB, aligned
		const what = windows.FILE_NOTIFY_CHANGE_FILE_NAME | windows.FILE_NOTIFY_CHANGE_DIR_NAME |
			windows.FILE_NOTIFY_CHANGE_ATTRIBUTES | windows.FILE_NOTIFY_CHANGE_SIZE | windows.FILE_NOTIFY_CHANGE_LAST_WRITE
		for {
			var n uint32
			err := windows.ReadDirectoryChanges(h, (*byte)(unsafe.Pointer(&buf[0])), uint32(len(buf)*8), true, what, &n, nil, 0)
			select {
			case <-w.stop:
				return
			default:
			}
			if err != nil {
				changed("", true)
				return
			}
			if n == 0 {
				changed("", true) // overflowed
				continue
			}
			for off := uint32(0); ; {
				info := (*windows.FileNotifyInformation)(unsafe.Pointer(uintptr(unsafe.Pointer(&buf[0])) + uintptr(off)))
				name := windows.UTF16ToString(unsafe.Slice(&info.FileName, info.FileNameLength/2))
				dir := path.Dir(strings.ReplaceAll(name, `\`, "/"))
				if dir == "." {
					dir = ""
				}
				changed(dir, false)
				if info.NextEntryOffset == 0 {
					break
				}
				off += info.NextEntryOffset
			}
		}
	}()
	return w, nil
}

func (w *watcher) Close() {
	w.once.Do(func() {
		close(w.stop)
		// The read may start again between cancel and exit: repeat.
		for {
			_ = windows.CancelIoEx(w.h, nil)
			select {
			case <-w.done:
				_ = windows.CloseHandle(w.h)
				return
			default:
				windows.SleepEx(20, false)
			}
		}
	})
}
