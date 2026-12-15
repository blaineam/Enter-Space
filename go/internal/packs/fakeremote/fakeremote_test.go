package fakeremote

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/blaineam/enter-space/go/internal/rcl"
)

func TestCopyFileStaysInsideDestination(t *testing.T) {
	root := t.TempDir()
	r := &Remote{Files: map[string]File{"a.txt": {Data: []byte("x")}}}
	call := func(dst, rel string) error {
		_, err := r.Call(context.Background(), "operations/copyfile", rcl.Params{"srcFs": "", "srcRemote": "a.txt", "dstFs": dst, "dstRemote": rel})
		return err
	}
	if err := call(root, "ok.txt"); err != nil {
		t.Fatalf("valid: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "ok.txt")); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"../evil.txt", "../../evil.txt", "..", "."} {
		if err := call(root, bad); err == nil {
			t.Fatalf("%q was accepted", bad)
		}
	}
}
