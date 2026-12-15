//go:build windows && (amd64 || arm64)

package cloudfiles

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/cfapi"
)

var (
	shell32            = windows.NewLazySystemDLL("shell32.dll")
	procSHChangeNotify = shell32.NewProc("SHChangeNotify")
)

// The registry layout for a cloud provider's entry in File Explorer's
// sidebar, as Microsoft documents it ("Integrate a Cloud Storage Provider").
// It is all per user: no administrator rights.
const (
	clsidKeys     = `Software\Classes\CLSID\`
	namespaceKeys = `Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\`
	hideIcons     = `Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel`
	folderCLSID   = `{0E5AAE11-A475-4c5b-AB00-C66DE400274E}`
)

func guidFor(s string) windows.GUID {
	sum := sha256.Sum256([]byte("enter-space-light:" + strings.ToLower(s)))
	g := windows.GUID{
		Data1: uint32(sum[0])<<24 | uint32(sum[1])<<16 | uint32(sum[2])<<8 | uint32(sum[3]),
		Data2: uint16(sum[4])<<8 | uint16(sum[5]),
		Data3: uint16(sum[6])<<8 | uint16(sum[7])&0x0fff | 0x4000,
	}
	copy(g.Data4[:], sum[8:16])
	g.Data4[0] = g.Data4[0]&0x3f | 0x80
	return g
}

func guidString(g windows.GUID) string {
	return fmt.Sprintf("{%08X-%04X-%04X-%02X%02X-%02X%02X%02X%02X%02X%02X}", g.Data1, g.Data2, g.Data3,
		g.Data4[0], g.Data4[1], g.Data4[2], g.Data4[3], g.Data4[4], g.Data4[5], g.Data4[6], g.Data4[7])
}

type regValue struct {
	key, name string
	str       string
	num       uint32
	isNum     bool
	expand    bool
}

func addToExplorer(root, name string) error {
	id := guidString(guidFor(root))
	base := clsidKeys + id
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	values := []regValue{
		{key: base, str: name},
		{key: base, name: "SortOrderIndex", num: 0x42, isNum: true},
		{key: base, name: "System.IsPinnedToNameSpaceTree", num: 1, isNum: true},
		{key: base + `\DefaultIcon`, str: exe + ",0"},
		{key: base + `\InProcServer32`, str: `%systemroot%\system32\shell32.dll`, expand: true},
		{key: base + `\Instance`, name: "CLSID", str: folderCLSID},
		{key: base + `\Instance\InitPropertyBag`, name: "Attributes", num: 0x11, isNum: true},
		{key: base + `\Instance\InitPropertyBag`, name: "TargetFolderPath", str: root},
		{key: base + `\ShellFolder`, name: "FolderValueFlags", num: 0x28, isNum: true},
		{key: base + `\ShellFolder`, name: "Attributes", num: 0xF080004D, isNum: true},
		{key: namespaceKeys + id, str: name},
		{key: hideIcons, name: id, num: 1, isNum: true},
	}
	for _, v := range values {
		k, _, err := registry.CreateKey(registry.CURRENT_USER, v.key, registry.SET_VALUE)
		if err != nil {
			return err
		}
		switch {
		case v.isNum:
			err = k.SetDWordValue(v.name, v.num)
		case v.expand:
			err = k.SetExpandStringValue(v.name, v.str)
		default:
			err = k.SetStringValue(v.name, v.str)
		}
		_ = k.Close()
		if err != nil {
			return err
		}
	}
	shellChanged()
	return nil
}

func removeFromExplorer(root string) {
	id := guidString(guidFor(root))
	base := clsidKeys + id
	for _, k := range []string{
		namespaceKeys + id,
		base + `\DefaultIcon`, base + `\InProcServer32`, base + `\Instance\InitPropertyBag`, base + `\Instance`, base + `\ShellFolder`, base,
	} {
		_ = registry.DeleteKey(registry.CURRENT_USER, k)
	}
	if k, err := registry.OpenKey(registry.CURRENT_USER, hideIcons, registry.SET_VALUE); err == nil {
		_ = k.DeleteValue(id)
		_ = k.Close()
	}
	shellChanged()
}

// shellID names a sync root to Explorer, in the form Windows requires:
// provider!user's SID!something unique to this folder.
func shellID(root string) (string, error) {
	u, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", err
	}
	g := guidFor(strings.ToLower(root))
	return "EnterSpaceLight!" + u.User.Sid.String() + "!" + strings.Trim(guidString(g), "{}"), nil
}

// registerShell tells Explorer about a drive's folder. That adds the sidebar
// entry, the status column and the cloud commands.
func registerShell(cfg Config, root, name string) error {
	id, err := shellID(root)
	if err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	return cfapi.RegisterShell(cfapi.ShellRoot{ID: id, Path: root, Name: name, Icon: exe + ",0", Version: cfg.Version})
}

func unregisterShell(cfg Config, root string) {
	id, err := shellID(root)
	if err == nil {
		err = cfapi.UnregisterShell(id)
	}
	if err != nil {
		cfg.Logf("removing %s from Explorer: %v", root, err)
	}
}

const syncRootRecords = `SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager\`

// shellRegistered asks Windows' own record whether Explorer knows the folder.
// Anything but a clear "no" counts as yes: the answer decides whether deletes
// must be kept.
func shellRegistered(root string) bool {
	id, err := shellID(root)
	if err != nil {
		return true
	}
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, syncRootRecords+id, registry.QUERY_VALUE)
	if err != nil {
		return !errors.Is(err, registry.ErrNotExist)
	}
	_ = k.Close()
	return true
}

// A letter made with DefineDosDevice shows the name of the disk the folder is
// on ("Windows (Y:)"). This per-user value replaces it; on Windows 11 the
// DriveIcons\…\DefaultLabel keys are ignored for such a letter.
const (
	mountPoints = `Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2\`
	labelValue  = "_LabelFromReg"
)

func setLetterLabel(letter, name string) {
	if name == "" {
		return
	}
	k, _, err := registry.CreateKey(registry.CURRENT_USER, mountPoints+letter[:1], registry.SET_VALUE)
	if err != nil {
		return
	}
	_ = k.SetStringValue(labelValue, name)
	_ = k.Close()
	shellChanged()
}

// clearLetterLabel removes the label only if it is still the one we set.
func clearLetterLabel(letter, name string) {
	k, err := registry.OpenKey(registry.CURRENT_USER, mountPoints+letter[:1], registry.QUERY_VALUE|registry.SET_VALUE)
	if err != nil {
		return
	}
	defer func() { _ = k.Close() }()
	if v, _, err := k.GetStringValue(labelValue); err != nil || v != name {
		return
	}
	_ = k.DeleteValue(labelValue)
	shellChanged()
}

func shellChanged() {
	if procSHChangeNotify.Find() == nil {
		_, _, _ = procSHChangeNotify.Call(0x08000000 /* SHCNE_ASSOCCHANGED */, 0, 0, 0)
	}
}

// ---- drive letters ----

const (
	dddRemoveDefinition   = 0x2
	dddExactMatchOnRemove = 0x4
)

// substitute gives root a drive letter ("X:"), for this user's session only.
func substitute(letter, root string) error {
	l, err := windows.UTF16PtrFromString(letter)
	if err != nil {
		return err
	}
	t, err := windows.UTF16PtrFromString(root)
	if err != nil {
		return err
	}
	return windows.DefineDosDevice(0, l, t)
}

func unsubstitute(letter, root string) {
	l, err := windows.UTF16PtrFromString(letter)
	if err != nil {
		return
	}
	t, err := windows.UTF16PtrFromString(root)
	if err != nil {
		return
	}
	_ = windows.DefineDosDevice(dddRemoveDefinition|dddExactMatchOnRemove, l, t)
}
