package rclone

import (
	"errors"
	"testing"
)

type closeResult struct {
	err    error
	closed int
}

func (c *closeResult) Close() error {
	c.closed++
	return c.err
}

func TestFinishDownload(t *testing.T) {
	good, goodDest := &closeResult{}, &closeResult{}
	if err := finishDownload(good, goodDest); err != nil {
		t.Fatal(err)
	}
	if good.closed != 1 || goodDest.closed != 1 {
		t.Fatalf("closed %d and %d times, want once each", good.closed, goodDest.closed)
	}

	// a remote checks what it sent when the download is closed
	badSource, dest := &closeResult{err: errors.New("hash mismatch")}, &closeResult{}
	wantErr(t, finishDownload(badSource, dest), "hash mismatch")
	if dest.closed != 1 {
		t.Fatal("destination was left open")
	}

	wantErr(t, finishDownload(&closeResult{}, &closeResult{err: errors.New("disk full")}), "disk full")
}
