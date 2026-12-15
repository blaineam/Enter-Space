package rclone

import (
	"bytes"
	"context"
	"fmt"
	"strings"
	"testing"
	"time"
)

func rangeFixture(t *testing.T) (string, []byte) {
	t.Helper()
	clearRangeObjectCache() // the remote name is reused with a new temp dir by every test
	dir := localRemote(t, "rr")
	data := make([]byte, 10_000)
	for i := range data {
		data[i] = byte(i % 251)
	}
	writeLocal(t, dir, "music/track.mp3", string(data))
	return "rr:music/track.mp3", data
}

func TestReadRangeWindows(t *testing.T) {
	path, data := rangeFixture(t)
	cases := []struct {
		name        string
		off, length int64
		want        []byte
	}{
		{"start", 0, 100, data[:100]},
		{"middle", 4321, 777, data[4321 : 4321+777]},
		{"to end exact", 9900, 100, data[9900:]},
		{"straddles EOF", 9990, 500, data[9990:]},
		{"at EOF", 10_000, 10, nil},
		{"past EOF", 20_000, 10, nil},
		{"zero length", 5, 0, nil},
		{"whole file", 0, 10_000, data},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, err := ReadRange(path, c.off, c.length)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(got, c.want) {
				t.Fatalf("got %d bytes, want %d", len(got), len(c.want))
			}
		})
	}
}

func TestReadRangeErrors(t *testing.T) {
	path, _ := rangeFixture(t)
	if _, err := ReadRange(path, -1, 10); err == nil {
		t.Error("negative offset should fail")
	}
	_, err := ReadRange("rr:music/missing.mp3", 0, 10)
	if err == nil || !strings.Contains(err.Error(), "failed to get object") {
		t.Errorf("missing file: %v", err)
	}
}

func TestReadRangeCapsLength(t *testing.T) {
	dir := localRemote(t, "rrbig")
	big := strings.Repeat("x", MaxReadRangeBytes+1000)
	writeLocal(t, dir, "big.bin", big)
	got, err := ReadRange("rrbig:big.bin", 0, MaxReadRangeBytes*2)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != MaxReadRangeBytes {
		t.Fatalf("len=%d, want cap %d", len(got), MaxReadRangeBytes)
	}
}

func TestReadRangeOnMemoryBackend(t *testing.T) {
	memoryRemote(t, "rrmem")
	// memory backend needs a bucket-style path; reuse a local fixture for
	// content and just assert the error path is clean for an absent object.
	if _, err := ReadRange("rrmem:bucket/none", 0, 10); err == nil {
		t.Error("expected error for absent object")
	}
}

func TestReadRangeHasABoundedTimeout(t *testing.T) {
	if ReadRangeTimeout <= 0 || ReadRangeTimeout > 2*time.Minute {
		t.Fatalf("ReadRangeTimeout = %v, want a finite bound of at most 2 minutes", ReadRangeTimeout)
	}
}

func TestDeadConnectionClassification(t *testing.T) {
	dead := []error{
		context.DeadlineExceeded,
		fmt.Errorf("read metadata failed: Propfind \"https://x\": context deadline exceeded"),
		fmt.Errorf("read tcp: connection reset by peer"),
		fmt.Errorf("write: broken pipe"),
		fmt.Errorf("Get \"https://x\": EOF"),
	}
	for _, e := range dead {
		if !isDeadConnectionError(e) {
			t.Errorf("%v should be treated as a dead connection", e)
		}
	}
	for _, e := range []error{nil, fmt.Errorf("failed to get object: object not found"), fmt.Errorf("permission denied")} {
		if isDeadConnectionError(e) {
			t.Errorf("%v must not trigger a retry", e)
		}
	}
}

func TestReadRangeReusesTheCachedObjectAndSurvivesAReset(t *testing.T) {
	// Its own remote name: the shared "rr" fixture name is reused by other tests with a new temp dir.
	dir := localRemote(t, "rrcache")
	data := make([]byte, 10_000)
	for i := range data {
		data[i] = byte(i % 251)
	}
	writeLocal(t, dir, "music/track.mp3", string(data))
	path := "rrcache:music/track.mp3"
	clearRangeObjectCache()
	if _, err := ReadRange(path, 0, 10); err != nil {
		t.Fatal(err)
	}
	if _, ok := cachedRangeObjectFor(path); !ok {
		t.Fatal("the object should be cached after the first read")
	}
	ResetNetworkConnections() // must not panic or invalidate correctness
	got, err := ReadRange(path, 100, 50)
	if err != nil || !bytes.Equal(got, data[100:150]) {
		t.Fatalf("read after cache/reset: err=%v equal=%t", err, bytes.Equal(got, data[100:150]))
	}
	dropCachedRangeObject(path)
	if _, ok := cachedRangeObjectFor(path); ok {
		t.Fatal("a dropped object must not be served from the cache")
	}
}

func TestReadRangeOnceAndRangeFileSize(t *testing.T) {
	dir := localRemote(t, "rronce")
	data := make([]byte, 5000)
	for i := range data {
		data[i] = byte(i % 199)
	}
	writeLocal(t, dir, "a/b.mp3", string(data))
	clearRangeObjectCache()

	got, err := ReadRangeOnce("rronce:a/b.mp3", 10, 20)
	if err != nil || !bytes.Equal(got, data[10:30]) {
		t.Fatalf("ReadRangeOnce: err=%v", err)
	}
	if size, err := RangeFileSize("rronce:a/b.mp3"); err != nil || size != 5000 {
		t.Fatalf("RangeFileSize = %d, %v; want 5000", size, err)
	}
	if size, err := RangeFileSize("rronce:a/missing.mp3"); err != nil || size != -1 {
		t.Fatalf("missing file: size=%d err=%v; want -1, nil (not an error to retry)", size, err)
	}
	if _, err := ReadRangeOnce("rronce:a/missing.mp3", 0, 10); err == nil {
		t.Fatal("reading a missing file must fail")
	}
	if _, err := ReadRangeOnce("rronce:a/b.mp3", -1, 10); err == nil {
		t.Fatal("negative offset must fail")
	}
}
