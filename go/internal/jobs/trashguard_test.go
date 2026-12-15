package jobs

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "github.com/rclone/rclone/backend/local"
	_ "github.com/rclone/rclone/backend/memory"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/object"

	"github.com/blaineam/enter-space/go/internal/settings"
)

func TestDeleteExcludedNeverReachesDeletedFiles(t *testing.T) {
	ctx := context.Background()
	dest := filepath.ToSlash(t.TempDir())
	job := settings.Job{Options: map[string]string{"delete_excluded": "true"}}
	if err := guardTrash(ctx, job, dest); err != nil {
		t.Fatal("refused with nothing to lose:", err)
	}
	// A drive of another computer, deeper inside, keeps its own.
	drive := dest + "/shared/drive"
	file := filepath.Join(filepath.FromSlash(drive), ".enterspace", "trash", "2031-01-01_abcdef", "a.txt")
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte("a"), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		dest   string
		refuse bool
	}{
		{dest, true},
		{drive, true},
		{drive + "/.enterspace/trash/2031-01-01_abcdef", true},
		{dest + "/elsewhere", false},
	} {
		err := guardTrash(ctx, job, c.dest)
		if (err != nil) != c.refuse || c.refuse && !strings.Contains(err.Error(), "deleted") {
			t.Errorf("%s: %v", c.dest, err)
		}
	}
	for _, harmless := range []map[string]string{nil, {"delete_excluded": "false"}, {"exclude": "*.tmp"}} {
		if err := guardTrash(ctx, settings.Job{Options: harmless}, drive); err != nil {
			t.Errorf("%v: %v", harmless, err)
		}
	}
	if !deletesExcluded(settings.Job{Options: map[string]string{"--delete-excluded": ""}}) {
		t.Error("the flag's other spelling slipped through")
	}
}

// Where a drive is a whole account, each bucket keeps its own trash.
func TestDeleteExcludedFindsABucketsDeletedFiles(t *testing.T) {
	ctx := context.Background()
	mem, err := fs.NewFs(ctx, ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	const name = "guard-bucket/.enterspace/trash/2031-01-01_abcdef/a.txt"
	o, err := mem.Put(ctx, strings.NewReader("a"), object.NewStaticObjectInfo(name, time.Now(), 1, true, nil, mem))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = o.Remove(ctx) }()
	job := settings.Job{Options: map[string]string{"delete_excluded": "true"}}
	for _, dest := range []string{":memory:", ":memory:guard-bucket"} {
		if err := guardTrash(ctx, job, dest); err == nil {
			t.Errorf("%s: allowed", dest)
		}
	}
}

func TestOptionsThatGetRoundTheProtectionAreRefused(t *testing.T) {
	for _, k := range []string{"include", "--include", "include-from", "include_from", "IncludeRule", "filter_from", "--filter-from", "FilterFrom", "_config", "_filter"} {
		if err := guardTrash(context.Background(), settings.Job{Options: map[string]string{k: "**"}}, t.TempDir()); err == nil {
			t.Errorf("%q was allowed", k)
		}
	}
}
