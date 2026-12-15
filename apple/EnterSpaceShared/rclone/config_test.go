package rclone

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config"
)

// writeConf writes a plaintext rclone.conf with one alias remote per
// name -> dir pair.
func writeConf(t *testing.T, path string, remotes map[string]string) {
	t.Helper()
	var b strings.Builder
	for name, dir := range remotes {
		b.WriteString("[" + name + "]\ntype = alias\nremote = " + dir + "\n\n")
	}
	if err := os.WriteFile(path, []byte(b.String()), 0o600); err != nil {
		t.Fatal(err)
	}
}

// The File Provider path: LoadConfig reads a config file, applies the FPE
// tuning and the caller's env JSON, and the sections become usable remotes.
func TestLoadConfigFileProviderPath(t *testing.T) {
	isolateGlobals(t, "ES_TEST_CUSTOM")
	dataDir := t.TempDir()
	writeLocal(t, dataDir, "hello.txt", "hi")
	conf := filepath.Join(t.TempDir(), "rclone.conf")
	writeConf(t, conf, map[string]string{"cfgalpha": dataDir})

	tmp := t.TempDir()
	if err := LoadConfig(conf, tmp, `{"ES_TEST_CUSTOM":"yes","RCLONE_CHECKERS":"3"}`); err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if got := config.GetConfigPath(); got != conf {
		t.Fatalf("config path %q, want %q", got, conf)
	}
	for k, want := range map[string]string{
		"ES_TEST_CUSTOM":           "yes",
		"RCLONE_TRANSFERS":         "1",
		"RCLONE_CHECKERS":          "3", // custom env applied after the defaults wins
		"RCLONE_NO_TRAVERSE":       "true",
		"RCLONE_BUFFER_SIZE":       "16k",
		"RCLONE_USE_MMAP":          "false",
		"TMPDIR":                   tmp,
		"HOME":                     tmp,
		"RCLONE_MAX_BUFFER_MEMORY": "0",
	} {
		if got := os.Getenv(k); got != want {
			t.Errorf("%s = %q, want %q", k, got, want)
		}
	}
	// GlobalOptionsInit ran, so the globals reflect the env.
	ci := fs.GetConfig(context.Background())
	if ci.Transfers != 1 || ci.Checkers != 3 || !ci.NoTraverse {
		t.Errorf("globals not initialised from env: transfers=%d checkers=%d noTraverse=%t", ci.Transfers, ci.Checkers, ci.NoTraverse)
	}

	out, err := ListPaginated("cfgalpha:", 10)
	if err != nil {
		t.Fatalf("list a section from the loaded file: %v", err)
	}
	if _, ok := decodeList(t, out)["hello.txt"]; !ok {
		t.Fatalf("listing %s lacks hello.txt", out)
	}
	if !strings.Contains(mustDump(t), "[cfgalpha]") {
		t.Fatal("DumpConfigPlaintext lacks the loaded section")
	}
}

func mustDump(t *testing.T) string {
	t.Helper()
	s, err := DumpConfigPlaintext()
	if err != nil {
		t.Fatalf("DumpConfigPlaintext: %v", err)
	}
	return s
}

func TestLoadConfigErrors(t *testing.T) {
	isolateGlobals(t)
	dir := t.TempDir()

	t.Run("missing file", func(t *testing.T) {
		err := LoadConfig(filepath.Join(dir, "nope.conf"), "", "")
		if !errors.Is(err, config.ErrorConfigFileNotFound) {
			t.Fatalf("want ErrorConfigFileNotFound, got %v", err)
		}
	})

	t.Run("bad env JSON and unwritable tempdir are ignored", func(t *testing.T) {
		conf := filepath.Join(dir, "ok.conf")
		writeConf(t, conf, map[string]string{"cfgok": t.TempDir()})
		home := os.Getenv("HOME")
		if err := LoadConfig(conf, filepath.Join(dir, "no-such-dir"), "{not json"); err != nil {
			t.Fatalf("LoadConfig: %v", err)
		}
		if os.Getenv("HOME") != home {
			t.Fatal("HOME moved to a temp dir that doesn't exist")
		}
	})

	t.Run("missing section", func(t *testing.T) {
		conf := filepath.Join(dir, "one.conf")
		writeConf(t, conf, map[string]string{"cfgonly": t.TempDir()})
		if err := LoadConfig(conf, "", ""); err != nil {
			t.Fatal(err)
		}
		_, err := ListPaginated("cfgabsent:", 10)
		wantErr(t, err, "didn't find section in config file")
	})
}

// A reload must drop cached backends: the Fs cache is keyed by remote name,
// so without the clear a remote whose settings changed on disk would keep
// being served by the backend built from the old ones.
func TestLoadConfigReloadDropsCachedFs(t *testing.T) {
	isolateGlobals(t)
	first, second := t.TempDir(), t.TempDir()
	writeLocal(t, first, "first.txt", "1")
	writeLocal(t, second, "second.txt", "2")
	conf := filepath.Join(t.TempDir(), "rclone.conf")

	writeConf(t, conf, map[string]string{"cfgmoving": first})
	if err := LoadConfig(conf, "", ""); err != nil {
		t.Fatal(err)
	}
	f1 := getTestFs(t, "cfgmoving:")
	if f2 := getTestFs(t, "cfgmoving:"); f2 != f1 {
		t.Fatal("same remote string must reuse the cached Fs")
	}
	if info, _ := GetFileInfo("cfgmoving:first.txt"); !strings.Contains(info, `"exists":true`) {
		t.Fatalf("first.txt not visible: %s", info)
	}

	writeConf(t, conf, map[string]string{"cfgmoving": second})
	if err := LoadConfig(conf, "", ""); err != nil {
		t.Fatal(err)
	}
	if f3 := getTestFs(t, "cfgmoving:"); f3 == f1 {
		t.Fatal("reload kept serving the Fs built from the old config")
	}
	if info, _ := GetFileInfo("cfgmoving:second.txt"); !strings.Contains(info, `"exists":true`) {
		t.Fatalf("remote still points at the old dir: %s", info)
	}
}

func TestSetConfigPath(t *testing.T) {
	isolateGlobals(t)
	conf := filepath.Join(t.TempDir(), "set.conf")
	writeConf(t, conf, map[string]string{"cfgset": t.TempDir()})
	if err := SetConfigPath(conf); err != nil {
		t.Fatal(err)
	}
	if config.GetConfigPath() != conf {
		t.Fatalf("config path %q", config.GetConfigPath())
	}
	if sections := config.FileSections(); len(sections) != 1 || sections[0] != "cfgset" {
		t.Fatalf("sections %v", sections)
	}
}

// Settings → Config Encryption: EncryptConfig rewrites the file encrypted, a
// fresh load needs RCLONE_CONFIG_PASS, a wrong or missing password fails
// instead of prompting, and DecryptConfig writes plaintext back.
func TestConfigEncryptionRoundTrip(t *testing.T) {
	isolateGlobals(t)
	conf := filepath.Join(t.TempDir(), "rclone.conf")
	writeConf(t, conf, map[string]string{"cfgsecret": t.TempDir()})
	if err := LoadConfig(conf, "", ""); err != nil {
		t.Fatal(err)
	}

	wantErr(t, EncryptConfig(""), "cannot be empty")
	if err := EncryptConfig("correct horse"); err != nil {
		t.Fatalf("EncryptConfig: %v", err)
	}
	onDisk, _ := os.ReadFile(conf)
	if !strings.Contains(string(onDisk), "RCLONE_ENCRYPT_V0:") || strings.Contains(string(onDisk), "cfgsecret") {
		t.Fatalf("config not encrypted on disk:\n%s", onDisk)
	}
	if !strings.Contains(mustDump(t), "[cfgsecret]") {
		t.Fatal("DumpConfigPlaintext must still render the decrypted config")
	}

	// A new process: no key in memory, never prompt.
	t.Setenv("RCLONE_ASK_PASSWORD", "false")
	for _, tc := range []struct {
		name, pass, errSubstr string
	}{
		{"no password", "", "not allowed to ask for password"},
		{"wrong password", "battery staple", "unable to decrypt configuration"},
		{"right password", "correct horse", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			config.ClearConfigPassword()
			t.Setenv("RCLONE_CONFIG_PASS", tc.pass)
			err := LoadConfig(conf, "", "")
			if tc.errSubstr != "" {
				wantErr(t, err, tc.errSubstr)
				return
			}
			if err != nil {
				t.Fatalf("LoadConfig: %v", err)
			}
			if s := config.FileSections(); len(s) != 1 || s[0] != "cfgsecret" {
				t.Fatalf("sections after decrypting load: %v", s)
			}
		})
	}

	if err := DecryptConfig(); err != nil {
		t.Fatal(err)
	}
	onDisk, _ = os.ReadFile(conf)
	if strings.Contains(string(onDisk), "RCLONE_ENCRYPT_V0:") || !strings.Contains(string(onDisk), "[cfgsecret]") {
		t.Fatalf("config not plaintext after DecryptConfig:\n%s", onDisk)
	}
}
