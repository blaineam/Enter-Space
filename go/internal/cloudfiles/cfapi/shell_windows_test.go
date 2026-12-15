//go:build windows && (amd64 || arm64)

package cfapi

import (
	"os"
	"testing"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// Registers a real folder with Explorer and takes it away again, which runs
// every interface ID and method position in shell_windows.go.
func TestRegisterShell(t *testing.T) {
	u, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.MkdirTemp("", "esl-shell-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	id := "EnterSpaceLight!" + u.User.Sid.String() + "!unit-test"
	root := ShellRoot{ID: id, Path: dir, Name: "ESL unit test", Icon: `C:\Windows\System32\shell32.dll,0`, Version: "1.0"}
	if err := RegisterShell(root); err != nil {
		t.Fatalf("register: %v", err)
	}
	t.Cleanup(func() { _ = UnregisterShell(id); _ = Unregister(dir) })
	key := `SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager\` + id
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, key, registry.QUERY_VALUE)
	if err != nil {
		t.Fatalf("Explorer has no record of it: %v", err)
	}
	name, _, err := k.GetStringValue("DisplayNameResource")
	_ = k.Close()
	if err != nil || name != root.Name {
		t.Fatalf("name recorded: %q %v", name, err)
	}
	// Registering again, as every reconnect does, must work.
	if err := RegisterShell(root); err != nil {
		t.Fatalf("register again: %v", err)
	}
	// The app's own registration follows Explorer's.
	if err := Register(dir, "EnterSpaceLight", "1.0", []byte("unit"), windows.GUID{Data1: 1}); err != nil {
		t.Fatalf("registering over it: %v", err)
	}
	if err := UnregisterShell(id); err != nil {
		t.Fatalf("unregister: %v", err)
	}
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, key, registry.QUERY_VALUE); err == nil {
		_ = k.Close()
		t.Fatal("Explorer still has a record of it")
	}
}
