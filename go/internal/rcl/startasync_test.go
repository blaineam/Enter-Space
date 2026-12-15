package rcl

import (
	"context"
	"strconv"
	"testing"
)

type fakeCaller struct{ got Params }

func (f *fakeCaller) Call(_ context.Context, _ string, in Params) (Params, error) {
	f.got = in
	return Params{"jobid": int64(7)}, nil
}

func TestStartAsyncBoundsParams(t *testing.T) {
	c := &fakeCaller{}
	id, err := StartAsync(context.Background(), c, "sync/copy", Params{"a": 1}, "g")
	if err != nil || id != 7 {
		t.Fatalf("id=%d err=%v", id, err)
	}
	if c.got["_async"] != true || c.got["_group"] != "g" {
		t.Fatalf("params %v", c.got)
	}
	big := make(Params, maxStartAsyncParams+1)
	for i := 0; i <= maxStartAsyncParams; i++ {
		big[strconv.Itoa(i)] = i
	}
	if len(big) <= maxStartAsyncParams {
		t.Fatalf("test setup: only %d unique keys", len(big))
	}
	if _, err := StartAsync(context.Background(), c, "m", big, ""); err == nil {
		t.Fatal("expected error for oversized params")
	}
}
