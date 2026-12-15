//go:build windows

package main

import (
	"fmt"
	"strings"

	"golang.org/x/sys/windows"
)

// tellKept shows where files that never reached the server are.
func tellKept(paths []string) {
	shown := paths
	if len(shown) > 10 {
		shown = shown[:10]
	}
	msg := fmt.Sprintf("%d files that were never uploaded have been kept on this PC (one that was only partly downloaded may be incomplete):\n\n%s", len(paths), strings.Join(shown, "\n"))
	if len(paths) > len(shown) {
		msg += "\n…and more in the same folders."
	}
	text, err1 := windows.UTF16PtrFromString(msg)
	title, err2 := windows.UTF16PtrFromString("Enter Space Light")
	if err1 != nil || err2 != nil {
		return
	}
	_, _ = windows.MessageBox(0, text, title, windows.MB_OK|windows.MB_ICONWARNING|windows.MB_SETFOREGROUND)
}
