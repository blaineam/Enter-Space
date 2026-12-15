package engine_test

// S3 gives a file's time in milliseconds when listing a folder and in whole
// seconds when asked about the file. This runs the engine against rclone's
// real S3 backend and a stand-in server, to check versions still match.

import (
	"net/http/httptest"
	"testing"

	"github.com/rclone/gofakes3"
	"github.com/rclone/gofakes3/s3mem"
	_ "github.com/rclone/rclone/backend/s3"
	"github.com/rclone/rclone/fs"

	"github.com/blaineam/enter-space/go/internal/cloudfiles/engine"
)

func TestS3VersionsMatchBetweenListingAndLookup(t *testing.T) {
	backend := s3mem.New()
	if err := backend.CreateBucket(ctx, "bucket"); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(gofakes3.New(backend).Server())
	defer srv.Close()
	times, ci := fs.AddConfig(ctx)
	ci.UseServerModTime = true // as drives open their remote
	f, err := fs.NewFs(times, ":s3,provider=Other,access_key_id=a,secret_access_key=b,force_path_style=true,endpoint='"+srv.URL+"':bucket")
	if err != nil {
		t.Fatal(err)
	}
	r := newRig(t, func(c *engine.Config) { c.Fs = f })
	r.local.write("a.txt", "one")
	r.push()
	r.open("seed") // nothing there: only so records come from listings too
	for _, content := range []string{"two!", "three", "four.."} {
		r.pull()
		r.local.write("a.txt", content)
		r.push()
	}
	r.pull()
	if got := r.local.names(); len(got) != 1 {
		t.Fatalf("spurious conflict copies: %v", got)
	}
	if !r.local.nodes["a.txt"].onDisk {
		t.Fatal("a refresh released a file nobody else had changed")
	}
	// Read a listed file, then delete it.
	if err := r.local.Release("a.txt"); err != nil {
		t.Fatal(err)
	}
	if got := r.local.read("a.txt"); got != "four.." {
		t.Fatalf("read %q", got)
	}
	if err := r.e.Delete(ctx, "a.txt", false); err != nil {
		t.Fatal("an unchanged file was refused:", err)
	}
}
