//go:build windows

package mounts

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/rclone/rclone/fs"

	"github.com/blaineam/enter-space/go/internal/cloudfiles"
	"github.com/blaineam/enter-space/go/internal/desktop"
	"github.com/blaineam/enter-space/go/internal/paths"
	"github.com/blaineam/enter-space/go/internal/settings"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// OSPlatform is the Windows implementation.
type OSPlatform struct{}

var (
	lettersMu     sync.Mutex
	failedLetters = map[byte]bool{}      // letters where a mount failed this session
	givenLetters  = map[byte]time.Time{} // recently handed out, mount still starting
)

// letterTaken reports whether Windows has any claim on a drive letter: a
// device (connected or not), or a remembered network drive that Explorer
// shows with a red X.
func letterTaken(l byte) bool {
	if mask, err := windows.GetLogicalDrives(); err == nil && mask&(1<<uint(l-'A')) != 0 {
		return true
	}
	k, err := registry.OpenKey(registry.CURRENT_USER, `Network\`+string(rune(l)), registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	_ = k.Close()
	return true
}

// autoLetter picks a letter, reserving it briefly so drives mounting at the
// same moment don't choose the same one.
func autoLetter() (string, error) {
	lettersMu.Lock()
	defer lettersMu.Unlock()
	mp, err := pickLetter(func(l byte) bool {
		return letterTaken(l) || time.Since(givenLetters[l]) < 20*time.Second
	}, failedLetters)
	if err == nil {
		givenLetters[mp[0]] = time.Now()
	}
	return mp, err
}

// MountFailed makes the next automatic attempt try a different letter.
func (OSPlatform) MountFailed(m settings.Mount, mountPoint string) {
	if strings.TrimSpace(m.MountPoint) != "" || !settings.IsDriveLetter(mountPoint) {
		return
	}
	lettersMu.Lock()
	defer lettersMu.Unlock()
	failedLetters[mountPoint[0]] = true
	delete(givenLetters, mountPoint[0])
}

// MountType picks rclone's mount implementation for a drive.
func (OSPlatform) MountType(m settings.Mount) string {
	return cloudfiles.MountType
}

// dropStaleLetter frees a letter this app gave a folder before a crash;
// such letters last until the user signs out.
func dropStaleLetter(letter string) {
	name, err := windows.UTF16PtrFromString(letter)
	if err != nil {
		return
	}
	buf := make([]uint16, 32768)
	if _, err := windows.QueryDosDevice(name, &buf[0], uint32(len(buf))); err != nil {
		return
	}
	target, ok := strings.CutPrefix(windows.UTF16ToString(buf), `\??\`)
	ours := filepath.Clean(filepath.Join(paths.StateDir(), "drive-files")) + `\`
	if !ok || len(target) <= len(ours) || !strings.EqualFold(target[:len(ours)], ours) {
		return
	}
	if _, connected := cloudfiles.DriveStatus(letter); connected {
		return
	}
	_ = windows.DefineDosDevice(0x2 /* remove */, name, nil)
}

// Prepare: "" → the next free letter (see pickLetter); "X:" must be free; a
// folder is used by the drive if it is empty or already this drive's.
func (OSPlatform) Prepare(m settings.Mount, _ settings.Prefs) (string, error) {
	done := func(mp string, err error) (string, error) {
		if err == nil {
			cloudfiles.Assign(mp, cloudfiles.Options{ID: m.ID, Name: m.Name, KeepDeleted: !m.PermanentDelete, ExpireDays: m.ExpireDays()})
		}
		return mp, err
	}
	mp := strings.TrimSpace(m.MountPoint)
	if mp == "" {
		for l := 'D'; l <= 'Z'; l++ {
			dropStaleLetter(string(l) + ":")
		}
		return done(autoLetter())
	}
	if settings.IsDriveLetter(mp) {
		letter := strings.ToUpper(mp[:1])
		dropStaleLetter(letter + ":")
		if letterTaken(letter[0]) {
			return "", fmt.Errorf("drive %s: is already in use (possibly by a disconnected network drive) — pick another letter or leave it automatic", letter)
		}
		return done(letter+":", nil)
	}
	mp = filepath.Clean(mp)
	if !filepath.IsAbs(mp) {
		return "", fmt.Errorf("%s must be a full path, like C:\\Users\\you\\Cloud", mp)
	}
	// The drive itself checks that the folder is safe to use.
	return done(mp, nil)
}

// Healthy lists the root of the drive.
func (OSPlatform) Healthy(mp string) error {
	p := mp
	if len(p) == 2 && p[1] == ':' {
		p += `\`
	}
	f, err := os.Open(p)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	_, err = f.Readdirnames(1)
	if err != nil && !errors.Is(err, io.EOF) {
		return err
	}
	return nil
}

// Released has nothing to clean up on Windows.
func (OSPlatform) Released(settings.Mount, string) {}

// Mounted: the drive letter itself is the Explorer integration. The letter
// is now Windows' to report as taken, so drop our reservation: after a quick
// disconnect the drive gets the same letter back.
func (OSPlatform) Mounted(_ settings.Mount, mountPoint string, _ settings.Prefs) {
	if settings.IsDriveLetter(mountPoint) {
		lettersMu.Lock()
		defer lettersMu.Unlock()
		delete(givenLetters, strings.ToUpper(mountPoint)[0])
	}
}

// Forget removes a deleted built-in drive's folder, keeping anything that
// was never uploaded.
func (OSPlatform) Forget(m settings.Mount, _ string) {
	kept, err := cloudfiles.Remove(m.ID)
	if err != nil {
		fs.Logf(nil, "esl: removing the drive's folder: %v", err)
	}
	if len(kept) > 0 {
		desktop.Notify("Files kept", fmt.Sprintf("%d files that weren't uploaded were kept in %s", len(kept), filepath.Dir(kept[0])))
		fs.Logf(nil, "esl: kept files that weren't uploaded: %s", strings.Join(kept, ", "))
	}
}

// FreeBytes of the volume holding dir.
func (OSPlatform) FreeBytes(dir string) int64 {
	_ = os.MkdirAll(dir, 0o700)
	p, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return 0
	}
	var free, total, totalFree uint64
	if err := windows.GetDiskFreeSpaceEx(p, &free, &total, &totalFree); err != nil {
		return 0
	}
	return int64(free)
}
