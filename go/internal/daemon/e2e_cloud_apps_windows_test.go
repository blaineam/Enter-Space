//go:build e2e && windows

// Real programs and Windows features against the built-in drive. These check
// what the drive's own tests can't: how other people's software saves, deletes
// and scans. Run with ESL_E2E_APPS=1 on any Windows PC or VM; the test binary
// is self-contained:
//
//	GOOS=windows go test -c -tags e2e,cmount -o esl-e2e.exe ./internal/daemon
//
// A program that isn't installed is skipped, and listed in the log. Set
// ESL_E2E_REQUIRE="libreoffice,vim" to fail instead, where it should be there.

package daemon_test

import (
	"archive/zip"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"

	"github.com/blaineam/enter-space/go/internal/client"
	"github.com/blaineam/enter-space/go/internal/paths"
)

type appDrive struct {
	t            *testing.T
	c            *client.Client
	id           string
	root, server string
	state        func() (root, status string)
}

func newAppDrive(t *testing.T, c *client.Client, home string, get func() status, name, mountPoint string, files map[string]string) *appDrive {
	server := filepath.Join(home, "server-"+name)
	must(t, os.MkdirAll(server, 0o755))
	old := time.Now().Add(-48 * time.Hour)
	for p, content := range files {
		full := filepath.Join(server, filepath.FromSlash(p))
		write(t, full, content)
		must(t, os.Chtimes(full, old, old))
	}
	conf, err := os.OpenFile(filepath.Join(home, "rclone.conf"), os.O_APPEND|os.O_WRONLY, 0o600)
	must(t, err)
	_, err = conf.WriteString("\n[" + name + "]\ntype = alias\nremote = " + server + "\n")
	must(t, err)
	must(t, conf.Close())
	var m struct{ ID string }
	must(t, c.Do(http.MethodPost, "/api/mounts", map[string]any{"name": name, "remote": name + ":", "autoMount": true, "mountPoint": mountPoint, "options": map[string]string{"dir_cache_time": "30s"}}, &m))
	d := &appDrive{t: t, c: c, id: m.ID, server: server}
	d.state = func() (root, st string) {
		for _, x := range get().Mounts {
			if x.ID == m.ID {
				root, st = x.State.MountPoint, x.State.Status
			}
		}
		return
	}
	d.waitFor("mounted")
	d.root, _ = d.state()
	if len(d.root) == 2 {
		d.root += `\`
	}
	logged, _ := os.ReadFile(paths.LogFile())
	t.Cleanup(func() {
		if t.Failed() {
			// This drive's part of the log.
			b, _ := os.ReadFile(paths.LogFile())
			if len(b) > len(logged) {
				b = b[len(logged):]
			}
			for _, line := range strings.Split(string(b), "\n") {
				t.Log("applog " + line)
			}
		}
		_ = c.Do(http.MethodDelete, "/api/mounts/"+m.ID, nil, nil)
		time.Sleep(3 * time.Second)
	})
	return d
}

func (d *appDrive) waitFor(want string) {
	d.t.Helper()
	eventually(d.t, 90*time.Second, "the drive to be "+want, func() bool { _, s := d.state(); return s == want })
}

func (d *appDrive) at(p string) string  { return filepath.Join(d.root, filepath.FromSlash(p)) }
func (d *appDrive) srv(p string) string { return filepath.Join(d.server, filepath.FromSlash(p)) }

// serverFiles lists every file on the server, apart from deleted ones.
func (d *appDrive) serverFiles() []string {
	var out []string
	_ = filepath.WalkDir(d.server, func(p string, e os.DirEntry, err error) error {
		if err == nil && e.IsDir() && e.Name() == ".enterspace" {
			return filepath.SkipDir
		}
		if err == nil && !e.IsDir() {
			r, _ := filepath.Rel(d.server, p)
			out = append(out, filepath.ToSlash(r))
		}
		return nil
	})
	sort.Strings(out)
	return out
}

// inTrash reports whether the server keeps a deleted file of this content
// that was at p.
func (d *appDrive) inTrash(p, content string) bool {
	found := false
	_ = filepath.WalkDir(filepath.Join(d.server, ".enterspace", "trash"), func(full string, e os.DirEntry, err error) error {
		if err == nil && !e.IsDir() && strings.HasSuffix(filepath.ToSlash(full), "/"+p) {
			if b, err := os.ReadFile(full); err == nil && string(b) == content {
				found = true
			}
		}
		return nil
	})
	return found
}

// deletedList is what the app offers to restore.
type deletedList struct {
	Files []struct{ ID, Path string }
	Total int
}

func (d *appDrive) deleted() (l deletedList) {
	d.t.Helper()
	must(d.t, d.c.Do(http.MethodGet, "/api/mounts/"+d.id+"/deleted", nil, &l))
	return l
}

// restore asks the app to put the deleted file at p back, and checks that it
// arrives on the server and in the drive.
func (d *appDrive) restore(p, content string) {
	d.t.Helper()
	for _, f := range d.deleted().Files {
		if f.Path != p {
			continue
		}
		var r struct{ Path string }
		must(d.t, d.c.Do(http.MethodPost, "/api/mounts/"+d.id+"/deleted/restore", map[string]string{"id": f.ID}, &r))
		if r.Path != p {
			d.t.Fatalf("restored %s as %s", p, r.Path)
		}
		eventually(d.t, 3*time.Minute, p+" to be back in the drive", func() bool {
			got, err := psTry("Get-Content -Raw -LiteralPath "+q(d.at(p)), 45*time.Second)
			return err == nil && got == content
		})
		if b, err := os.ReadFile(d.srv(p)); err != nil || string(b) != content {
			d.t.Errorf("%s wasn't restored on the server: %q %v", p, b, err)
		}
		return
	}
	d.t.Errorf("%s isn't offered for restoring: %+v", p, d.deleted())
}

// onServer waits for the server to hold exactly these files, and keeps
// watching long enough for a late duplicate or resurrection to show.
func (d *appDrive) onServer(want ...string) {
	d.t.Helper()
	sort.Strings(want)
	is := func() bool { return strings.Join(d.serverFiles(), "|") == strings.Join(want, "|") }
	deadline := time.Now().Add(2 * time.Minute)
	for !is() && time.Now().Before(deadline) {
		time.Sleep(time.Second)
	}
	time.Sleep(12 * time.Second)
	if !is() {
		d.t.Fatalf("the server has %q, want %q", d.serverFiles(), want)
	}
}

func (d *appDrive) serverHolds(p, want string) {
	d.t.Helper()
	eventually(d.t, 2*time.Minute, "the server's "+p, func() bool {
		b, err := os.ReadFile(d.srv(p))
		return err == nil && strings.TrimRight(string(b), "\r\n") == want
	})
}

func need(t *testing.T, what, found string) {
	t.Helper()
	if found != "" {
		return
	}
	if strings.Contains(os.Getenv("ESL_E2E_REQUIRE"), what) {
		t.Fatalf("%s is required here but wasn't found", what)
	}
	t.Skipf("%s isn't installed", what)
}

func firstExisting(patterns ...string) string {
	for _, p := range patterns {
		if m, _ := filepath.Glob(p); len(m) > 0 {
			sort.Strings(m)
			return m[len(m)-1]
		}
	}
	return ""
}

// command runs a program as its own process, with a time limit.
func command(t *testing.T, limit time.Duration, name string, args ...string) (string, error) {
	t.Helper()
	cmd := exec.Command(name, args...)
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		return "", err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return out.String(), err
	case <-time.After(limit):
		_ = exec.Command("taskkill", "/T", "/F", "/PID", itoa(cmd.Process.Pid)).Run()
		t.Fatalf("%s didn't finish within %s:\n%s", name, limit, out.String())
		return "", nil
	}
}

// LibreOffice's own load and store, through its scripting interface: the same
// save code as the menu command.
const officeScript = `
import os, subprocess, sys, time, uno
from com.sun.star.beans import PropertyValue

def prop(name, value):
    p = PropertyValue(); p.Name = name; p.Value = value; return p

soffice, profile, mode, path, text = sys.argv[1:6]
proc = subprocess.Popen([soffice, "--headless", "--norestore", "--nolockcheck",
    "-env:UserInstallation=" + uno.systemPathToFileUrl(profile),
    "--accept=pipe,name=eslqa;urp;"])
try:
    local = uno.getComponentContext()
    resolver = local.ServiceManager.createInstanceWithContext("com.sun.star.bridge.UnoUrlResolver", local)
    # The first launch with a new profile can take minutes on a slow PC.
    started = time.time()
    while time.time() - started < 300 and proc.poll() is None:
        try:
            ctx = resolver.resolve("uno:pipe,name=eslqa;urp;StarOffice.ComponentContext"); break
        except Exception:
            time.sleep(1)
    else:
        sys.exit("LibreOffice didn't start after %ds, exit code %s" % (time.time() - started, proc.poll()))
    desktop = ctx.ServiceManager.createInstanceWithContext("com.sun.star.frame.Desktop", ctx)
    hidden = (prop("Hidden", True),)
    url = uno.systemPathToFileUrl(path)
    if mode == "create":
        doc = desktop.loadComponentFromURL("private:factory/swriter", "_blank", 0, hidden)
        doc.Text.setString(text)
        filters = {".docx": "MS Word 2007 XML", ".odt": "writer8"}
        doc.storeToURL(url, (prop("FilterName", filters[os.path.splitext(path)[1]]),))
    else:
        doc = desktop.loadComponentFromURL(url, "_blank", 0, hidden)
        if doc is None:
            sys.exit("LibreOffice couldn't open the file")
        doc.Text.setString(doc.Text.getString() + text)
        doc.store()
    doc.close(True)
    try:
        desktop.terminate()
    except Exception:
        pass
finally:
    try:
        proc.wait(60)
    except subprocess.TimeoutExpired:
        proc.kill()
`

// documentText returns the words in a .docx or .odt.
func documentText(p string) string {
	z, err := zip.OpenReader(p)
	if err != nil {
		return ""
	}
	defer func() { _ = z.Close() }()
	for _, f := range z.File {
		if f.Name == "word/document.xml" || f.Name == "content.xml" {
			r, err := f.Open()
			if err != nil {
				return ""
			}
			b, _ := io.ReadAll(r)
			_ = r.Close()
			return string(b)
		}
	}
	return ""
}

func libreOfficeSaves(t *testing.T, c *client.Client, home string, get func() status) {
	soffice := firstExisting(`C:\Program Files\LibreOffice\program\soffice.exe`)
	python := firstExisting(`C:\Program Files\LibreOffice\program\python.exe`)
	need(t, "libreoffice", soffice)
	need(t, "libreoffice", python)
	script := filepath.Join(home, "office.py")
	write(t, script, officeScript)
	profile := filepath.Join(home, "lo-profile")
	office := func(mode, path, text string) {
		t.Helper()
		if out, err := command(t, 8*time.Minute, python, script, soffice, profile, mode, path, text); err != nil {
			t.Fatalf("LibreOffice %s %s: %v\n%s", mode, path, err, out)
		}
	}
	d := newAppDrive(t, c, home, get, "office", "", map[string]string{"keep.txt": "keep"})
	made := filepath.Join(home, "made")
	must(t, os.MkdirAll(made, 0o755))
	want := []string{"keep.txt"}
	for _, name := range []string{"report.docx", "letter.odt"} {
		office("create", filepath.Join(made, name), "written on the server")
		b, err := os.ReadFile(filepath.Join(made, name))
		must(t, err)
		must(t, os.WriteFile(d.srv(name), b, 0o644))
		want = append(want, name)
	}
	eventually(t, 3*time.Minute, "the documents to appear", func() bool {
		_, a := os.Lstat(d.at("report.docx"))
		_, b := os.Lstat(d.at("letter.odt"))
		return a == nil && b == nil
	})
	for _, name := range []string{"report.docx", "letter.odt"} {
		// Opened while online-only, saved twice.
		for _, text := range []string{" FIRSTEDIT", " SECONDEDIT"} {
			office("edit", d.at(name), text)
			eventually(t, 2*time.Minute, name+" with "+text+" on the server", func() bool {
				return strings.Contains(documentText(d.srv(name)), strings.TrimSpace(text))
			})
		}
	}
	// A new document saved straight into the drive.
	office("create", d.at("fresh.docx"), "FRESHDOC")
	want = append(want, "fresh.docx")
	// No conflict copies, lock files or temporary files left behind.
	d.onServer(want...)
	for _, name := range []string{"report.docx", "letter.odt"} {
		if text := documentText(d.srv(name)); !strings.Contains(text, "FIRSTEDIT") || !strings.Contains(text, "SECONDEDIT") {
			t.Errorf("%s lost an edit", name)
		}
	}
}

func vimSaves(t *testing.T, c *client.Client, home string, get func() status) {
	vim := firstExisting(`C:\Program Files\Vim\vim*\vim.exe`, `C:\Program Files\Vim\vim.exe`, `C:\tools\vim\vim*\vim.exe`)
	if vim == "" {
		vim, _ = exec.LookPath("vim.exe")
	}
	need(t, "vim", vim)
	d := newAppDrive(t, c, home, get, "vim", "", map[string]string{"a.txt": "one", "b.txt": "one", "c.txt": "one"})
	for file, setting := range map[string]string{
		"a.txt": "set backupcopy=no writebackup nobackup",  // rename the original away
		"b.txt": "set backupcopy=yes writebackup nobackup", // write over it
		"c.txt": "set backupcopy=auto writebackup nobackup",
	} {
		out, err := command(t, 2*time.Minute, vim, "-N", "-u", "NONE", "-i", "NONE", "-n", "-es",
			"-c", setting, "-c", "%s/one/saved by vim/", "-c", "wq", d.at(file))
		if err != nil {
			t.Fatalf("vim %s (%s): %v\n%s", file, setting, err, out)
		}
	}
	for _, file := range []string{"a.txt", "b.txt", "c.txt"} {
		d.serverHolds(file, "saved by vim")
	}
	d.onServer("a.txt", "b.txt", "c.txt")
}

// psTry is ps for questions whose hanging is itself an answer.
func psTry(script string, limit time.Duration) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()
	cmd := exec.CommandContext(ctx, "powershell", "-NoProfile", "-NonInteractive", "-Command", "$ErrorActionPreference='Stop'; "+script)
	cmd.WaitDelay = 5 * time.Second
	b, err := cmd.CombinedOutput()
	if ctx.Err() != nil {
		return strings.TrimSpace(string(b)), fmt.Errorf("no answer within %s", limit)
	}
	return strings.TrimSpace(string(b)), err
}

// recycled looks in the Recycle Bin for a file of this content. It lists
// first and reads each candidate separately, logging what it finds: a
// recycled copy that can't be read can't be restored.
func recycled(t *testing.T, content string) (found, unreadable bool) {
	t.Helper()
	list, err := psTry(`$ErrorActionPreference='SilentlyContinue'; Get-ChildItem -Force -Recurse -File -LiteralPath 'C:\$Recycle.Bin' | Where-Object { $_.Name -like '$R*' -and $_.Length -eq `+itoa(len(content))+` } | ForEach-Object { '{0}|0x{1:X}' -f $_.FullName, [int]$_.Attributes }`, time.Minute)
	t.Logf("Recycle Bin candidates (path|attributes): %q (%v)", list, err)
	for _, line := range strings.Split(list, "\n") {
		p, attrs, ok := strings.Cut(strings.TrimSpace(line), "|")
		if !ok {
			continue
		}
		got, err := psTry("Get-Content -Raw -LiteralPath "+q(p), 45*time.Second)
		t.Logf("  reading %s (%s): %q %v", p, attrs, got, err)
		switch {
		case err != nil:
			unreadable = true
		case got == content:
			found = true
		}
	}
	return found, unreadable
}

// The Delete key goes through this shell call. Whatever Windows decides, the
// two sides must agree, and "recycle" must not mean gone for good silently.
func recycleBinDeletes(t *testing.T, c *client.Client, home string, get func() status, mountPoint, name string) {
	d := newAppDrive(t, c, home, get, name, mountPoint, map[string]string{
		"downloaded.txt": "recycle me, downloaded " + name,
		"online.txt":     "recycle me, never downloaded " + name,
		"keep.txt":       "keep",
	})
	if _, err := ps(t, "Get-Content -LiteralPath "+q(d.at("downloaded.txt"))); err != nil {
		t.Fatal(err)
	}
	run(t, "Get-ChildItem -LiteralPath "+q(d.root)+" | Out-Null")
	for _, file := range []string{"downloaded.txt", "online.txt"} {
		content := "recycle me, downloaded " + name
		if file == "online.txt" {
			content = "recycle me, never downloaded " + name
		}
		out, err := ps(t, "Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile("+q(d.at(file))+", 'OnlyErrorDialogs', 'SendToRecycleBin')")
		time.Sleep(20 * time.Second)
		_, lerr := os.Lstat(d.at(file))
		_, serr := os.Stat(d.srv(file))
		here, there := lerr == nil, serr == nil
		t.Logf("Recycle Bin delete of %s: error=%v %s | in the drive: %v, on the server: %v", file, err, out, here, there)
		bin, unreadable := recycled(t, content)
		kept := d.inTrash(file, content)
		t.Logf("  in the Recycle Bin and readable: %v; unreadable candidates: %v; kept on the server: %v", bin, unreadable, kept)
		switch {
		case here != there:
			t.Errorf("%s: the drive and the server disagree (drive %v, server %v)", file, here, there)
		case !there && err != nil:
			t.Errorf("%s: Windows reported failure but the file is gone", file)
		case !there && !kept:
			// Whatever Windows' Recycle Bin did, the server must still
			// have it.
			t.Errorf("%s: deleted from the server and not in Deleted files", file)
		case !there:
			d.restore(file, content)
			run(t, "Remove-Item -LiteralPath "+q(d.at(file))+" -Force")
			eventually(t, time.Minute, "the restored file to be deleted again", func() bool {
				_, err := os.Stat(d.srv(file))
				return os.IsNotExist(err)
			})
		}
	}
	if _, err := os.Stat(d.srv("online.txt")); err == nil {
		// Refused above. Deleting it without the Recycle Bin is deliberate,
		// and works.
		run(t, "Remove-Item -LiteralPath "+q(d.at("online.txt"))+" -Force")
		eventually(t, time.Minute, "the deliberate delete", func() bool {
			_, err := os.Stat(d.srv("online.txt"))
			return os.IsNotExist(err)
		})
		if !d.inTrash("online.txt", "recycle me, never downloaded "+name) {
			t.Error("a deliberately deleted file isn't in Deleted files")
		}
	}
	if _, err := os.Stat(d.srv("keep.txt")); err != nil {
		t.Error("an untouched file disappeared")
	}
}

// Content that hasn't reached the server exists only on this PC. Recycling it
// at once (within the quiet time before an upload) must leave it somewhere.
func recycleUnsent(t *testing.T, c *client.Client, home string, get func() status) {
	d := newAppDrive(t, c, home, get, "binunsent", filepath.Join(home, "mnt", "BinUnsent"), map[string]string{
		"edited.txt": "as the server has it", "keep.txt": "keep",
	})
	run(t, "Get-Content -LiteralPath "+q(d.at("edited.txt"))+" | Out-Null")
	for file, content := range map[string]string{
		"edited.txt":   "edited here and never sent anywhere",
		"brandnew.txt": "made here and never sent anywhere, brand new",
	} {
		out, err := ps(t, "Add-Type -AssemblyName Microsoft.VisualBasic; [IO.File]::WriteAllText("+q(d.at(file))+", "+q(content)+"); [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile("+q(d.at(file))+", 'OnlyErrorDialogs', 'SendToRecycleBin')")
		time.Sleep(25 * time.Second)
		here, _ := os.ReadFile(d.at(file))
		onServer, _ := os.ReadFile(d.srv(file))
		kept := d.inTrash(file, content)
		bin, _ := recycled(t, content)
		t.Logf("recycling unsent %s: error=%v %s | in the drive %q, on the server %q, in the server's Deleted files %v, in the Recycle Bin %v", file, err, out, here, onServer, kept, bin)
		if string(here) != content && string(onServer) != content && !kept && !bin {
			t.Errorf("%s: its only copy is gone", file)
		}
	}
}

// Recycling a folder that holds both downloaded and never-downloaded files:
// whatever Windows does, every file must still be on the server or readable in
// the Recycle Bin.
func recycleBinFolder(t *testing.T, c *client.Client, home string, get func() status) {
	files := map[string]string{
		"album/seen.txt":        "folder recycle: this one was downloaded",
		"album/unseen.txt":      "folder recycle: never downloaded at all",
		"album/deeper/also.txt": "folder recycle: deeper and never downloaded",
		"keep.txt":              "keep",
	}
	d := newAppDrive(t, c, home, get, "binwhole", filepath.Join(home, "mnt", "BinWhole"), files)
	run(t, "Get-ChildItem -Recurse -LiteralPath "+q(d.root)+" | Out-Null; Get-Content -LiteralPath "+q(d.at("album/seen.txt"))+" | Out-Null")
	out, err := ps(t, "Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory("+q(d.at("album"))+", 'OnlyErrorDialogs', 'SendToRecycleBin')")
	time.Sleep(25 * time.Second)
	t.Logf("Recycle Bin delete of a folder: error=%v %s | server: %q", err, out, d.serverFiles())
	for p, content := range files {
		if b, err := os.ReadFile(d.srv(p)); err == nil && string(b) == content {
			continue
		}
		if !d.inTrash(p, content) {
			t.Errorf("%s: gone from the server and not in Deleted files", p)
		}
	}
	if t.Failed() {
		return
	}
	// Everything that went can be had back.
	for p, content := range files {
		if _, err := os.Stat(d.srv(p)); os.IsNotExist(err) {
			d.restore(p, content)
		}
	}
	// Emptying is what destroys.
	run(t, "Remove-Item -LiteralPath "+q(d.at("keep.txt"))+" -Force")
	eventually(t, time.Minute, "keep.txt in Deleted files", func() bool { return d.inTrash("keep.txt", "keep") })
	var emptied struct{ Removed int }
	must(t, d.c.Do(http.MethodPost, "/api/mounts/"+d.id+"/deleted/empty", nil, &emptied))
	if emptied.Removed < 1 || d.deleted().Total != 0 || d.inTrash("keep.txt", "keep") {
		t.Errorf("emptying removed %d and left %+v", emptied.Removed, d.deleted())
	}
	if b, err := os.ReadFile(d.srv("album/unseen.txt")); err != nil || string(b) != files["album/unseen.txt"] {
		t.Errorf("emptying touched a restored file: %q %v", b, err)
	}
}

// Changes made while the app isn't connected must never delete anything.
func changesWhileDisconnected(t *testing.T, c *client.Client, home string, get func() status) {
	d := newAppDrive(t, c, home, get, "offline", filepath.Join(home, "mnt", "Offline"), map[string]string{
		"read.txt": "downloaded before", "unread.txt": "never downloaded", "dir/inner.txt": "inside",
	})
	run(t, "Get-Content -LiteralPath "+q(d.at("read.txt"))+" | Out-Null; Get-ChildItem -LiteralPath "+q(d.root)+" | Out-Null; Get-ChildItem -LiteralPath "+q(d.at("dir"))+" | Out-Null")
	folder := d.root
	must(t, c.Do(http.MethodPost, "/api/mounts/"+d.id+"/disconnect", nil, nil))
	d.waitFor("unmounted")
	for _, script := range []string{
		"Remove-Item -LiteralPath " + q(filepath.Join(folder, "read.txt")) + " -Force",
		"Rename-Item -LiteralPath " + q(filepath.Join(folder, "unread.txt")) + " -NewName 'unread-renamed.txt'",
		"Rename-Item -LiteralPath " + q(filepath.Join(folder, "dir")) + " -NewName 'dir-renamed'",
		"[IO.File]::WriteAllText(" + q(filepath.Join(folder, "made-offline.txt")) + ", 'made while disconnected')",
	} {
		out, err := ps(t, script)
		t.Logf("while disconnected: %s → %v %s", script, err, out)
	}
	must(t, c.Do(http.MethodPost, "/api/mounts/"+d.id+"/connect", nil, nil))
	d.waitFor("mounted")
	time.Sleep(45 * time.Second)
	for p, want := range map[string]string{"read.txt": "downloaded before", "unread.txt": "never downloaded", "dir/inner.txt": "inside"} {
		if b, err := os.ReadFile(d.srv(p)); err != nil || string(b) != want {
			t.Errorf("the server lost %s: %v %q", p, err, b)
		}
		if got, err := ps(t, "Get-Content -Raw -LiteralPath "+q(d.at(p))); err != nil || got != want {
			t.Errorf("%s can't be read after reconnecting: %v %q", p, err, got)
		}
	}
	if _, err := os.Stat(filepath.Join(folder, "made-offline.txt")); err == nil {
		d.serverHolds("made-offline.txt", "made while disconnected")
	}
	t.Logf("server afterwards: %q", d.serverFiles())
}

// Windows gives up on a delete or a folder after about a minute: a slow upload
// must not hold either up.
func browsingDuringASlowUpload(t *testing.T, c *client.Client, home string, get func() status) {
	d := newAppDrive(t, c, home, get, "slow", "", map[string]string{"a.txt": "a", "b.txt": "b", "other/x.txt": "x"})
	run(t, "Get-ChildItem -LiteralPath "+q(d.root)+" | Out-Null")
	must(t, c.Do(http.MethodPut, "/api/prefs", map[string]any{"bwLimit": "300k"}, nil))
	defer func() { must(t, c.Do(http.MethodPut, "/api/prefs", map[string]any{}, nil)) }()
	run(t, "$b=New-Object byte[] (30MB); [IO.File]::WriteAllBytes("+q(d.at("large.bin"))+", $b)")
	time.Sleep(12 * time.Second) // the upload is under way (it takes ~100s)
	if st, err := os.Stat(d.srv("large.bin")); err == nil && st.Size() == 30<<20 {
		t.Fatal("the upload wasn't slowed down, so this checks nothing")
	}
	for what, script := range map[string]string{
		"open another folder": "Get-ChildItem -LiteralPath " + q(d.at("other")) + " | Out-Null",
		"delete another file": "Remove-Item -LiteralPath " + q(d.at("a.txt")),
		"rename another file": "Rename-Item -LiteralPath " + q(d.at("b.txt")) + " -NewName 'b2.txt'",
	} {
		start := time.Now()
		run(t, script)
		took := time.Since(start)
		t.Logf("%s during an upload took %s", what, took.Round(100*time.Millisecond))
		if took > 25*time.Second {
			t.Errorf("%s waited for the upload (%s)", what, took)
		}
	}
	eventually(t, 5*time.Minute, "the large file", func() bool {
		st, err := os.Stat(d.srv("large.bin"))
		return err == nil && st.Size() == 30<<20
	})
	d.onServer("b2.txt", "large.bin", "other/x.txt")
}

// A virus scan reads what it can: it must not download everything. GitHub's
// runners exclude C: and D: from Defender, so this only means something on a
// PC or VM with Defender on.
func defenderScan(t *testing.T, c *client.Client, home string, get func() status) {
	d := newAppDrive(t, c, home, get, "scan", filepath.Join(home, "mnt", "Scan"), map[string]string{"one.txt": "1111", "two.txt": "2222", "sub/three.txt": "3333"})
	run(t, "Get-ChildItem -Recurse -LiteralPath "+q(d.root)+" | Out-Null")
	out, err := ps(t, "Start-MpScan -ScanType CustomScan -ScanPath "+q(d.root))
	if err != nil {
		need(t, "defender", "")
		t.Skip("Defender can't scan here: " + out)
	}
	time.Sleep(20 * time.Second)
	for _, p := range []string{"one.txt", "two.txt", "sub/three.txt"} {
		if !onlineOnly(t, d.at(p)) {
			t.Errorf("a Defender scan downloaded %s", p)
		}
	}
	d.onServer("one.txt", "sub/three.txt", "two.txt")
}

// How a large file streams: with the connection slowed to 2 MB/s, how long
// until the first bytes, how long to jump near the end, and whether the rest
// is downloaded anyway. The numbers are logged; only wrong data fails.
func streamingReads(t *testing.T, c *client.Client, home string, get func() status) {
	const size = 120 << 20
	block := make([]byte, 1<<20)
	data := make([]byte, 0, size)
	for i := range size >> 20 {
		for j := range block {
			block[j] = byte(i)
		}
		data = append(data, block...)
	}
	d := newAppDrive(t, c, home, get, "stream", filepath.Join(home, "mnt", "Stream"), map[string]string{"movie.bin": string(data)})
	run(t, "Get-ChildItem -LiteralPath "+q(d.root)+" | Out-Null")
	must(t, c.Do(http.MethodPut, "/api/prefs", map[string]any{"bwLimit": "2M"}, nil))
	defer func() { must(t, c.Do(http.MethodPut, "/api/prefs", map[string]any{}, nil)) }()
	// One program holds the file open, as a player does.
	out := run(t, "$sw=[Diagnostics.Stopwatch]::StartNew(); $f=[IO.File]::Open("+q(d.at("movie.bin"))+", 'Open', 'Read', 'ReadWrite'); $b=New-Object byte[] 4096; "+
		"[void]$f.Read($b,0,4096); $first=$sw.Elapsed.TotalSeconds; $a=$b[0]; "+
		"$sw.Restart(); [void]$f.Seek(110MB,'Begin'); [void]$f.Read($b,0,4096); $seek=$sw.Elapsed.TotalSeconds; $z=$b[0]; "+
		"Start-Sleep 20; $f.Close(); '{0:N1} {1} {2:N1} {3}' -f $first,$a,$seek,$z")
	fields := strings.Fields(out)
	if len(fields) != 4 || fields[1] != "0" || fields[3] != "110" {
		t.Fatalf("wrong data from a streamed read: %q", out)
	}
	attrs := attributes(t, d.at("movie.bin"))
	t.Logf("STREAMING at 2 MB/s, 120 MB file: first bytes after %ss, jump to 110 MB took %ss (a full download takes ~60s); %d MB on disk after 20s more; still partly online: %v", fields[0], fields[2], allocated(t, d.at("movie.bin"))>>20, attrs&0x00400000 != 0)
}

// A drive letter shows the drive's name, not the system disk's.
func namedLetter(t *testing.T, c *client.Client, home string, get func() status) {
	d := newAppDrive(t, c, home, get, "lettername", "", map[string]string{"a.txt": "one"})
	label := run(t, "(New-Object -ComObject Shell.Application).NameSpace(17).ParseName("+q(d.root)+").Name")
	if !strings.HasPrefix(label, "lettername (") {
		t.Errorf("the drive letter is shown as %q", label)
	}
}

// Explorer only offers cloud status, "Free up space" and "Always keep on this
// device" for folders it has its own record of. It may only have one while
// deletes are kept on the server.
func shownInExplorer(t *testing.T, c *client.Client, home string, get func() status) {
	d := newAppDrive(t, c, home, get, "explorer", "", map[string]string{"a.txt": "one", "online.txt": "never opened"})
	records := func() []string {
		k, err := registry.OpenKey(registry.LOCAL_MACHINE, `SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager`, registry.ENUMERATE_SUB_KEYS)
		if errors.Is(err, registry.ErrNotExist) {
			return nil
		}
		must(t, err)
		defer func() { _ = k.Close() }()
		all, err := k.ReadSubKeyNames(-1)
		must(t, err)
		var ours []string
		for _, n := range all {
			if sk, err := registry.OpenKey(k, n, registry.QUERY_VALUE); err == nil {
				if v, _, err := sk.GetStringValue("DisplayNameResource"); err == nil && v == "explorer" {
					ours = append(ours, n)
				}
				_ = sk.Close()
			}
		}
		return ours
	}
	if got := records(); len(got) != 1 {
		t.Fatalf("Explorer's records of the drive: %q", got)
	}
	letter := strings.TrimSuffix(d.root, `\`)
	label := run(t, "(New-Object -ComObject Shell.Application).NameSpace(17).ParseName("+q(letter+`\`)+").Name")
	if !strings.HasPrefix(label, "explorer (") {
		t.Errorf("the drive letter is shown as %q", label)
	}
	run(t, "Get-ChildItem -LiteralPath "+q(d.root)+" | Out-Null; Get-Content -LiteralPath "+q(d.at("a.txt"))+" | Out-Null")

	// Turning keeping off must take the drive out of Explorer, without
	// losing anything on either side.
	setKeep := func(keep bool) {
		t.Helper()
		must(t, c.Do(http.MethodPut, "/api/mounts/"+d.id, map[string]any{"name": "explorer", "remote": "explorer:", "mountPoint": "", "autoMount": true, "permanentDelete": !keep}, nil))
		time.Sleep(15 * time.Second)
		d.waitFor("mounted")
		d.root, _ = d.state()
		if len(d.root) == 2 {
			d.root += `\`
		}
		eventually(t, 2*time.Minute, "the files to be there", func() bool {
			_, a := os.Lstat(d.at("a.txt"))
			_, b := os.Lstat(d.at("online.txt"))
			return a == nil && b == nil
		})
		d.onServer("a.txt", "online.txt", "unsent.txt")
		for p, want := range map[string]string{"a.txt": "changed, not sent", "online.txt": "never opened", "unsent.txt": "new, not sent"} {
			if got := run(t, "Get-Content -Raw -LiteralPath "+q(d.at(p))); got != want {
				t.Errorf("%s reads %q", p, got)
			}
		}
	}
	// Changes that haven't been sent must survive Windows forgetting and
	// relearning the folder: make some while disconnected.
	folder := ""
	for _, x := range get().Mounts {
		if x.ID == d.id && x.Sync != nil {
			folder = x.Sync.Folder
		}
	}
	if folder == "" {
		t.Fatal("no folder reported for the drive")
	}
	must(t, c.Do(http.MethodPost, "/api/mounts/"+d.id+"/disconnect", nil, nil))
	d.waitFor("unmounted")
	run(t, "[IO.File]::WriteAllText("+q(filepath.Join(folder, "a.txt"))+", 'changed, not sent'); [IO.File]::WriteAllText("+q(filepath.Join(folder, "unsent.txt"))+", 'new, not sent')")
	must(t, c.Do(http.MethodPut, "/api/mounts/"+d.id, map[string]any{"name": "explorer", "remote": "explorer:", "mountPoint": "", "autoMount": true, "permanentDelete": true}, nil))
	must(t, c.Do(http.MethodPost, "/api/mounts/"+d.id+"/connect", nil, nil))
	d.waitFor("mounted")
	d.serverHolds("a.txt", "changed, not sent")
	d.serverHolds("unsent.txt", "new, not sent")
	setKeep(false)
	if got := records(); len(got) != 0 {
		t.Fatalf("not keeping deleted files, but Explorer still has: %q", got)
	}
	setKeep(true)
	t.Logf("Explorer's records after turning keeping back on: %q", records())
	if got := records(); len(got) != 1 {
		t.Errorf("turning keeping back on didn't return the drive to Explorer: %q", got)
	}

	must(t, c.Do(http.MethodDelete, "/api/mounts/"+d.id, nil, nil))
	eventually(t, 60*time.Second, "Explorer to forget the removed drive", func() bool { return len(records()) == 0 })
}

func cloudApps(t *testing.T, c *client.Client, home string, get func() status) {
	t.Run("shown in Explorer", func(t *testing.T) {
		if os.Getenv("ESL_E2E_SHELL") != "1" {
			t.Skip("set ESL_E2E_SHELL=1: it registers the test's drives with Explorer")
		}
		shownInExplorer(t, c, home, get)
	})
	t.Run("the drive letter has the drive's name", func(t *testing.T) {
		if os.Getenv("ESL_E2E_SHELL") != "1" {
			t.Skip("set ESL_E2E_SHELL=1: it changes how Explorer shows the test's drives")
		}
		namedLetter(t, c, home, get)
	})
	t.Run("LibreOffice saves", func(t *testing.T) { libreOfficeSaves(t, c, home, get) })
	t.Run("Vim saves", func(t *testing.T) { vimSaves(t, c, home, get) })
	t.Run("Recycle Bin on a folder drive", func(t *testing.T) {
		recycleBinDeletes(t, c, home, get, filepath.Join(home, "mnt", "Bin"), "binfolder")
	})
	t.Run("Recycle Bin on a drive letter", func(t *testing.T) { recycleBinDeletes(t, c, home, get, "", "binletter") })
	t.Run("Recycle Bin with unsent changes", func(t *testing.T) { recycleUnsent(t, c, home, get) })
	t.Run("Recycle Bin on a whole folder", func(t *testing.T) { recycleBinFolder(t, c, home, get) })
	t.Run("changes while disconnected", func(t *testing.T) { changesWhileDisconnected(t, c, home, get) })
	t.Run("browsing during a slow upload", func(t *testing.T) { browsingDuringASlowUpload(t, c, home, get) })
	t.Run("streaming reads", func(t *testing.T) { streamingReads(t, c, home, get) })
	t.Run("Defender scan", func(t *testing.T) { defenderScan(t, c, home, get) })
}

func itoa(n int) string { return strconv.Itoa(n) }

// allocated is how much of a file is really on the disk.
func allocated(t *testing.T, p string) int64 {
	t.Helper()
	ptr, err := windows.UTF16PtrFromString(p)
	must(t, err)
	var high uint32
	proc := windows.NewLazySystemDLL("kernel32.dll").NewProc("GetCompressedFileSizeW")
	low, _, callErr := proc.Call(uintptr(unsafe.Pointer(ptr)), uintptr(unsafe.Pointer(&high)))
	if uint32(low) == 0xffffffff && callErr != windows.ERROR_SUCCESS {
		t.Logf("size on disk: %v", callErr)
		return -1
	}
	return int64(high)<<32 | int64(uint32(low))
}
