//go:build e2e && windows

package daemon_test

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"

	"github.com/blaineam/enter-space/go/internal/client"
	"github.com/blaineam/enter-space/go/internal/paths"
)

// The built-in drive is used from other processes, as real programs use it:
// Windows treats the provider's own file access differently.
func ps(t *testing.T, script string) (string, error) {
	t.Helper()
	cmd := exec.Command("powershell", "-NoProfile", "-NonInteractive", "-Command", "$ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; "+script)
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		return "", err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return strings.TrimSpace(out.String()), err
	case <-time.After(2 * time.Minute):
		_ = cmd.Process.Kill()
		<-done
		t.Fatalf("hung: %s\n%s", script, out.String())
		return "", nil
	}
}

func run(t *testing.T, script string) string {
	t.Helper()
	out, err := ps(t, script)
	if err != nil {
		t.Fatalf("%s: %v\n%s", script, err, out)
	}
	return out
}

func q(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

func attributes(t *testing.T, p string) uint32 {
	t.Helper()
	ptr, err := windows.UTF16PtrFromString(p)
	must(t, err)
	a, err := windows.GetFileAttributes(ptr)
	must(t, err)
	return a
}

// onlineOnly: the content isn't on this PC.
func onlineOnly(t *testing.T, p string) bool { return attributes(t, p)&0x00400000 != 0 }

func cloudDrive(t *testing.T, c *client.Client, home string, get func() status, name, mountPoint string) {
	server := filepath.Join(home, "server-"+name)
	must(t, os.MkdirAll(filepath.Join(server, "docs"), 0o755))
	big := bytes.Repeat([]byte("enter space light "), 500000) // 9 MB
	must(t, os.WriteFile(filepath.Join(server, "big.bin"), big, 0o644))
	write(t, filepath.Join(server, "hello.txt"), "hello from the server")
	write(t, filepath.Join(server, "docs", "notes.txt"), "notes")
	write(t, filepath.Join(server, "docs", "deep", "er.txt"), "deeper")
	old := time.Now().Add(-48 * time.Hour)
	for _, p := range []string{"big.bin", "hello.txt", "docs/notes.txt", "docs/deep/er.txt"} {
		must(t, os.Chtimes(filepath.Join(server, p), old, old))
	}
	conf, err := os.OpenFile(filepath.Join(home, "rclone.conf"), os.O_APPEND|os.O_WRONLY, 0o600)
	must(t, err)
	_, err = conf.WriteString("\n[" + name + "]\ntype = alias\nremote = " + server + "\n")
	must(t, err)
	must(t, conf.Close())

	var m struct{ ID string }
	body := map[string]any{"name": name, "remote": name + ":", "autoMount": true, "mountPoint": mountPoint, "options": map[string]string{"dir_cache_time": "30s"}}
	must(t, c.Do(http.MethodPost, "/api/mounts", body, &m))
	connected := func() (root, state string) {
		for _, x := range get().Mounts {
			if x.ID == m.ID {
				if x.State.Error != "" {
					t.Logf("drive: %s %s", x.State.Status, x.State.Error)
				}
				root, state = x.State.MountPoint, x.State.Status
			}
		}
		return
	}
	var root string
	eventually(t, 60*time.Second, "the drive", func() bool {
		var s string
		root, s = connected()
		return s == "mounted"
	})
	if len(root) == 2 {
		root += `\`
	}
	t.Logf("drive at %s", root)
	t.Cleanup(func() {
		if !t.Failed() {
			return
		}
		b, _ := os.ReadFile(paths.LogFile())
		if len(b) > 12000 {
			b = b[len(b)-12000:]
		}
		for _, line := range strings.Split(string(b), "\n") {
			t.Log("log: " + line)
		}
	})
	at := func(p string) string { return filepath.Join(root, filepath.FromSlash(p)) }
	srv := func(p string) string { return filepath.Join(server, filepath.FromSlash(p)) }
	serverHas := func(p, want string) {
		t.Helper()
		eventually(t, 90*time.Second, "the server to have "+p, func() bool {
			b, err := os.ReadFile(srv(p))
			return err == nil && string(b) == want
		})
	}
	serverLacks := func(p string) {
		t.Helper()
		eventually(t, 90*time.Second, "the server to lose "+p, func() bool {
			_, err := os.Stat(srv(p))
			return os.IsNotExist(err)
		})
	}
	read := func(p string) string { t.Helper(); return run(t, "Get-Content -Raw -LiteralPath "+q(at(p))) }

	// Listing downloads nothing.
	out := run(t, "(Get-ChildItem -LiteralPath "+q(root)+" | Sort-Object Name | ForEach-Object Name) -join ','")
	if out != "big.bin,docs,hello.txt" {
		t.Fatalf("listing: %q", out)
	}
	if !onlineOnly(t, at("hello.txt")) || !onlineOnly(t, at("big.bin")) {
		t.Fatal("listing downloaded files")
	}
	// Reading does.
	if got := read("hello.txt"); got != "hello from the server" {
		t.Fatalf("read %q", got)
	}
	sum := sha256.Sum256(big)
	if got := run(t, "[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes("+q(at("big.bin"))+"))).Replace('-','')"); !strings.EqualFold(got, hex.EncodeToString(sum[:])) {
		t.Fatalf("9 MB download is wrong: %s", got)
	}
	// Opening a folder records what it showed, straight away.
	run(t, "Get-ChildItem -LiteralPath "+q(at("docs/deep"))+" | Out-Null")
	eventually(t, 3*time.Second, "records for the opened folder", func() bool {
		matches, _ := filepath.Glob(filepath.Join(home, "state", "drives", "*", "items.json"))
		for _, p := range matches {
			if b, err := os.ReadFile(p); err == nil && bytes.Contains(b, []byte(`"docs/deep/er.txt":{"print"`)) {
				return true
			}
		}
		return false
	})
	if got := read("docs/deep/er.txt"); got != "deeper" {
		t.Fatalf("read in a subfolder: %q", got)
	}

	// New file, edit, new folder.
	run(t, "[IO.File]::WriteAllText("+q(at("new.txt"))+", 'made on the PC')")
	serverHas("new.txt", "made on the PC")
	run(t, "[IO.File]::WriteAllText("+q(at("hello.txt"))+", 'edited on the PC')")
	serverHas("hello.txt", "edited on the PC")
	run(t, "New-Item -ItemType Directory -Path "+q(at("made/inside"))+" | Out-Null; [IO.File]::WriteAllText("+q(at("made/inside/f.txt"))+", 'inside')")
	serverHas("made/inside/f.txt", "inside")

	// Rename a file and a folder.
	run(t, "Rename-Item -LiteralPath "+q(at("new.txt"))+" -NewName 'renamed.txt'")
	serverHas("renamed.txt", "made on the PC")
	serverLacks("new.txt")
	run(t, "Rename-Item -LiteralPath "+q(at("made"))+" -NewName 'moved'")
	serverHas("moved/inside/f.txt", "inside")
	serverLacks("made")

	// The two ways editors save over a file.
	run(t, "[IO.File]::WriteAllText("+q(at("~swap.tmp"))+", 'saved by replace'); [IO.File]::Replace("+q(at("~swap.tmp"))+", "+q(at("hello.txt"))+", [NullString]::Value)")
	serverHas("hello.txt", "saved by replace")
	run(t, "[IO.File]::WriteAllText("+q(at("save.tmp"))+", 'saved by move'); cmd /c move /y "+q(at("save.tmp"))+" "+q(at("renamed.txt"))+" | Out-Null")
	serverHas("renamed.txt", "saved by move")

	// A save that parks the original under a name nobody has listed.
	run(t, "[IO.File]::WriteAllText("+q(at("pptNEW1.tmp"))+", 'saved like an office app'); Rename-Item -LiteralPath "+q(at("hello.txt"))+" -NewName 'ppt3F2A.tmp'; Rename-Item -LiteralPath "+q(at("pptNEW1.tmp"))+" -NewName 'hello.txt'; Remove-Item -LiteralPath "+q(at("ppt3F2A.tmp")))
	serverHas("hello.txt", "saved like an office app")
	// Renaming to .tmp with nothing taking its place: the name comes back.
	run(t, "Rename-Item -LiteralPath "+q(at("hello.txt"))+" -NewName 'parked.tmp'")
	eventually(t, 2*time.Minute, "the file to get its name back", func() bool {
		_, e1 := os.Lstat(at("hello.txt"))
		_, e2 := os.Lstat(at("parked.tmp"))
		return e1 == nil && os.IsNotExist(e2)
	})
	serverHas("hello.txt", "saved like an office app")
	run(t, "[IO.File]::WriteAllText("+q(at("hello.txt"))+", 'saved by replace')")
	serverHas("hello.txt", "saved by replace")

	// Appending to a file that was never downloaded.
	write(t, srv("journal.txt"), "first line;")
	eventually(t, 3*time.Minute, "journal.txt to appear", func() bool { _, err := os.Lstat(at("journal.txt")); return err == nil })
	if !onlineOnly(t, at("journal.txt")) {
		t.Fatal("journal.txt was downloaded early")
	}
	run(t, "[IO.File]::AppendAllText("+q(at("journal.txt"))+", ' second line')")
	serverHas("journal.txt", "first line; second line")
	run(t, "Remove-Item -LiteralPath "+q(at("journal.txt")))
	serverLacks("journal.txt")

	// Delete a file, then a folder with things in it.
	run(t, "Remove-Item -LiteralPath "+q(at("renamed.txt")))
	serverLacks("renamed.txt")
	run(t, "Remove-Item -LiteralPath "+q(at("moved"))+" -Recurse -Force")
	serverLacks("moved")

	// Delete, then at once move a never-downloaded file into the same name:
	// the delete, sent a moment later, must not take the moved file.
	write(t, srv("replaced.txt"), "to be deleted")
	write(t, srv("mover.txt"), "never downloaded, must survive")
	eventually(t, 3*time.Minute, "both to appear", func() bool {
		_, a := os.Lstat(at("replaced.txt"))
		_, b := os.Lstat(at("mover.txt"))
		return a == nil && b == nil
	})
	run(t, "Remove-Item -LiteralPath "+q(at("replaced.txt"))+"; Rename-Item -LiteralPath "+q(at("mover.txt"))+" -NewName 'replaced.txt'")
	serverHas("replaced.txt", "never downloaded, must survive")
	serverLacks("mover.txt")
	time.Sleep(10 * time.Second)
	serverHas("replaced.txt", "never downloaded, must survive")
	// Delete inside a folder, then rename the folder straight away.
	run(t, "New-Item -ItemType Directory -Path "+q(at("quick"))+" | Out-Null; [IO.File]::WriteAllText("+q(at("quick/secret.txt"))+", 's'); [IO.File]::WriteAllText("+q(at("quick/stays.txt"))+", 'k')")
	serverHas("quick/secret.txt", "s")
	serverHas("quick/stays.txt", "k")
	run(t, "Remove-Item -LiteralPath "+q(at("quick/secret.txt"))+"; Rename-Item -LiteralPath "+q(at("quick"))+" -NewName 'quicker'")
	serverHas("quicker/stays.txt", "k")
	serverLacks("quicker/secret.txt")
	serverLacks("quick")
	run(t, "Remove-Item -LiteralPath "+q(at("quicker"))+" -Recurse -Force; Remove-Item -LiteralPath "+q(at("replaced.txt")))
	serverLacks("quicker")
	serverLacks("replaced.txt")

	// "Free up space" and "Always keep on this device".
	run(t, "attrib.exe +U -P "+q(at("big.bin")))
	eventually(t, 60*time.Second, "the local copy to be released", func() bool { return onlineOnly(t, at("big.bin")) })
	run(t, "attrib.exe +P -U "+q(at("big.bin")))
	eventually(t, 90*time.Second, "the file to be downloaded", func() bool { return !onlineOnly(t, at("big.bin")) })

	// Changes made on the server show up, and nothing deleted comes back.
	write(t, srv("from-server.txt"), "added elsewhere")
	write(t, srv("docs/notes.txt"), "notes, changed elsewhere")
	must(t, os.Remove(srv("docs/deep/er.txt")))
	eventually(t, 3*time.Minute, "server changes to appear", func() bool {
		a, err1 := ps(t, "Get-Content -Raw -LiteralPath "+q(at("from-server.txt")))
		b, err2 := ps(t, "Get-Content -Raw -LiteralPath "+q(at("docs/notes.txt")))
		_, err3 := os.Lstat(at("docs/deep/er.txt"))
		return err1 == nil && a == "added elsewhere" && err2 == nil && b == "notes, changed elsewhere" && os.IsNotExist(err3)
	})
	for _, gone := range []string{"new.txt", "renamed.txt", "made", "moved", "save.tmp", "~swap.tmp", "docs/deep/er.txt"} {
		if _, err := os.Stat(srv(gone)); !os.IsNotExist(err) {
			t.Errorf("%s is back on the server", gone)
		}
	}

	// Disconnect and reconnect: same contents, nothing lost or duplicated.
	must(t, c.Do(http.MethodPost, "/api/mounts/"+m.ID+"/disconnect", nil, nil))
	eventually(t, 60*time.Second, "disconnect", func() bool { _, s := connected(); return s == "unmounted" })
	must(t, c.Do(http.MethodPost, "/api/mounts/"+m.ID+"/connect", nil, nil))
	eventually(t, 60*time.Second, "reconnect", func() bool { _, s := connected(); return s == "mounted" })
	if got := read("hello.txt"); got != "saved by replace" {
		t.Fatalf("after reconnect: %q", got)
	}
	time.Sleep(10 * time.Second) // the first sync after connecting
	var names []string
	must(t, filepath.WalkDir(server, func(p string, d os.DirEntry, err error) error {
		if err == nil && d.IsDir() && d.Name() == ".enterspace" {
			return filepath.SkipDir // deleted files, checked elsewhere
		}
		if err == nil && !d.IsDir() {
			r, _ := filepath.Rel(server, p)
			names = append(names, filepath.ToSlash(r))
		}
		return err
	}))
	if got := strings.Join(names, ","); got != "big.bin,docs/notes.txt,from-server.txt,hello.txt" {
		t.Fatalf("server ends with %s", got)
	}

	// A program that keeps a file open while writing: nothing half-written is
	// sent, and the whole file arrives afterwards.
	run(t, "$f=[IO.File]::Open("+q(at("slow.txt"))+", 'Create', 'Write', 'Read'); $w=New-Object IO.StreamWriter($f); $w.Write('first half, '); $w.Flush(); Start-Sleep 9; $w.Write('second half'); $w.Close()")
	serverHas("slow.txt", "first half, second half")

	// Changed on both sides at once: both versions survive.
	if got := read("from-server.txt"); got != "added elsewhere" {
		t.Fatalf("read %q", got)
	}
	write(t, srv("from-server.txt"), "the server's newer version of this file")
	run(t, "[IO.File]::WriteAllText("+q(at("from-server.txt"))+", 'this PC wrote something else')")
	eventually(t, 2*time.Minute, "both versions on the server", func() bool {
		var all []string
		matches, _ := filepath.Glob(srv("from-server*"))
		for _, p := range matches {
			b, _ := os.ReadFile(p)
			all = append(all, string(b))
		}
		joined := strings.Join(all, "|")
		return len(all) == 2 && strings.Contains(joined, "the server's newer version of this file") && strings.Contains(joined, "this PC wrote something else")
	})

	// Moving things out of the drive must never lose them, whether or not
	// Windows allows it.
	outside := filepath.Join(home, "outside-"+name)
	must(t, os.MkdirAll(outside, 0o755))
	moveOut := func(file, content string, downloadFirst bool) {
		t.Helper()
		write(t, srv(file), content)
		eventually(t, 3*time.Minute, file+" to appear", func() bool { _, err := os.Lstat(at(file)); return err == nil })
		if downloadFirst {
			if got := read(file); got != content {
				t.Fatalf("read %q", got)
			}
		}
		out, err := ps(t, "Move-Item -LiteralPath "+q(at(file))+" -Destination "+q(outside))
		t.Logf("move out (%s, downloaded first: %v): err=%v %s", file, downloadFirst, err, out)
		time.Sleep(8 * time.Second)
		moved, movedErr := ps(t, "Get-Content -Raw -LiteralPath "+q(filepath.Join(outside, file)))
		onServer, serverErr := os.ReadFile(srv(file))
		arrived := movedErr == nil && moved == content
		kept := serverErr == nil && string(onServer) == content
		if !arrived && !kept {
			t.Fatalf("%s was lost by moving it out: at the destination %q (%v), on the server %q (%v)", file, moved, movedErr, onServer, serverErr)
		}
		t.Logf("  arrived outside: %v, still on the server: %v", arrived, kept)
		if arrived {
			// It left the drive, so it leaves the server too.
			serverLacks(file)
		}
		if downloadFirst && !arrived {
			t.Errorf("a downloaded file couldn't be moved out")
		}
	}
	moveOut("take-downloaded.txt", "moved after reading", true)
	moveOut("take-online.txt", "moved without ever reading", false)

	// A file that never reaches the server survives removing the drive.
	run(t, "[IO.File]::WriteAllText("+q(at("~$unsent.docx"))+", 'only on this PC')")
	time.Sleep(5 * time.Second)
	folder := ""
	for _, x := range driveFolders(t, c, m.ID) {
		folder = x
	}
	if folder == "" {
		t.Fatal("no folder reported for the drive")
	}

	// Removing the drive leaves the server alone.
	must(t, c.Do(http.MethodDelete, "/api/mounts/"+m.ID, nil, nil))
	eventually(t, 60*time.Second, "removal", func() bool { _, err := os.Stat(at("hello.txt")); return err != nil })
	eventually(t, 60*time.Second, "the folder to be cleared", func() bool {
		_, err := os.Stat(filepath.Join(folder, "hello.txt"))
		return os.IsNotExist(err)
	})
	if got := run(t, "Get-Content -Raw -LiteralPath "+q(filepath.Join(folder, "~$unsent.docx"))); got != "only on this PC" {
		t.Fatalf("the file that never uploaded: %q", got)
	}
	if b, err := os.ReadFile(srv("hello.txt")); err != nil || string(b) != "saved by replace" {
		t.Fatalf("removing the drive changed the server: %v %q", err, b)
	}
}

func cloudDrives(t *testing.T, c *client.Client, home string, get func() status) {
	t.Run("with a drive letter", func(t *testing.T) { cloudDrive(t, c, home, get, "lettered", "") })
	t.Run("as a folder", func(t *testing.T) { cloudDrive(t, c, home, get, "foldered", filepath.Join(home, "mnt", "My Drive")) })
}

// driveFolders returns the real folder behind a connected drive.
func driveFolders(t *testing.T, c *client.Client, id string) []string {
	t.Helper()
	var s struct {
		Mounts []struct {
			ID   string `json:"id"`
			Sync *struct {
				Folder string `json:"folder"`
			} `json:"sync"`
		} `json:"mounts"`
	}
	must(t, c.Do(http.MethodGet, "/api/status", nil, &s))
	var out []string
	for _, m := range s.Mounts {
		if m.ID == id && m.Sync != nil {
			out = append(out, m.Sync.Folder)
		}
	}
	return out
}
